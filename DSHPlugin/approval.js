import { verify } from 'node:crypto'
import { lstat, readFile, realpath } from 'node:fs/promises'
import { homedir } from 'node:os'
import { isAbsolute, join, relative, resolve } from 'node:path'

const extensions = new Set('swift m mm h c cpp js jsx ts tsx java kt py go rb rs md txt'.split(' '))
const sensitive = /secret|passw|pwd|credential|cert|key|auth|cookie|token|private|wallet|login|identity|account|config|settings|\.env|密钥|密码|隐私/i
const manual = { kind: 'manual' }
const eligible = new Set(['read', 'job_list', 'list_agents'])

// Keep the identity of an execution ONLY if native policy returned `ask`.
// Never change its outcome or register an approval answerer. No transcript,
// file inspection, model work or review messages before a real UI request.
function liveAsks(ctx) {
  const calls = new WeakMap()
  ctx.on('tools/pre-execute', async (exec, next) => {
    const gate = await next()
    if (gate.kind === 'ask' && eligible.has(exec.name) && exec.agent?.session && !exec.parent) {
      const session = exec.agent.session
      let live = calls.get(session)
      if (!live) calls.set(session, live = new Map())
      if (live.has(exec.callId)) live.set(exec.callId, null)
      else live.set(exec.callId, { exec, gate })
    }
    return gate
  }, { prepend: true })
  ctx.on('session/event', (session, event) => {
    const live = calls.get(session)
    if (!live?.size) return
    if (event.type === 'approval/asked') {
      const { callId, id, toolName, reason } = event.data
      const item = live.get(callId)
      if (!item) return
      if (item.ask || item.exec.name !== toolName || item.gate.reason !== reason) live.set(callId, null)
      else item.ask = id
    } else if (event.type === 'approval/decided') {
      for (const [call, item] of live) if (item?.ask === event.data.id) live.delete(call)
    } else if (event.type === 'turn/end') live.clear()
  })
  ctx.on('tools/result', exec => { calls.get(exec.agent?.session)?.delete(exec.callId) })
  return ({ id, call, name }) => {
    const agent = ctx.get('agents')?.get(id)
    const item = calls.get(agent?.session)?.get(call)
    const exec = item?.exec
    if (!item?.ask || exec.agent !== agent || exec.name !== name || exec.signal.aborted || exec.host !== undefined
        || agent.session.header.origin === 'subagent' || !exec.definition
        || ctx.get('tools')?.get(name) !== exec.definition) return
    return item
  }
}

async function classify(ctx, { exec, gate }) {
  const { name, arguments: args, agent: { session } } = exec
  // Never infer safety from free-form reasons, or pass them to the model.
  // A native denial doesn't expose its risk grade. Never auto-allow a
  // referred file read (its contents are unknown), or any explained denial.
  const prefix = `Auto review denied tool "${name}"`
  const referred = gate.reason === prefix || gate.reason?.startsWith(prefix + ': ')
  if (!referred && (gate.reason !== undefined || gate.displayReason !== undefined)) return manual
  if (!args || typeof args !== 'object' || Array.isArray(args)) return manual
  const info = { kind: name, referred: !!referred, adviceOnly: !!referred && (name === 'read' || gate.reason !== prefix) }
  if (name !== 'read') return Object.keys(args).length === 0 ? info : manual

  const directory = ctx.get('workingDirectory')
  if (Object.keys(args).some(key => !['file_path', 'offset', 'limit'].includes(key))
      || typeof args.file_path !== 'string' || !args.file_path || args.file_path.length > 1024 || /[\\\x00-\x1f]/.test(args.file_path)
      || args.file_path.split('/').includes('..') || !directory || directory.host(session)) return manual
  const offset = args.offset === undefined ? 1 : args.offset
  const limit = args.limit === undefined ? 2000 : args.limit
  if (!Number.isSafeInteger(offset) || offset < 1 || offset > 1e7
      || !Number.isSafeInteger(limit) || limit < 1 || limit > 2000) return manual
  const cwd = directory.get(session)
  if (!isAbsolute(cwd) || cwd === '/' || cwd === homedir() || cwd !== session.header.cwd
      || cwd.split('/').some(part => part.startsWith('.') || part === 'Library')
      || /^\/(System|Library|Applications|private|etc|dev|usr|var|bin|sbin)(\/|$)/.test(cwd)) return manual
  const target = resolve(cwd, args.file_path)
  const path = relative(cwd, target)
  const ext = /\.([a-z]+)$/i.exec(path)?.[1].toLowerCase()
  if (!extensions.has(ext) || sensitive.test(path) || isAbsolute(path)
      || path.split('/').some(part => !/^[a-z0-9_][a-z0-9_ .-]*$/i.test(part))) return manual
  // Never read the file. Reject links, special files, and paths that change
  // while the model is thinking. The local evidence never leaves this Host.
  if (await realpath(target) !== target) return manual
  const stat = await lstat(target)
  if (!stat.isFile() || stat.nlink !== 1 || stat.size > 512 * 1024) return manual
  const area = /^(docs?|tests?|src|sources)\//i.exec(path)?.[1].toLowerCase() ?? 'project'
  return { ...info, area, ext, offset, limit, evidence: [target, stat.dev, stat.ino, stat.size, stat.ctimeMs] }
}

// A same-user notification socket alone is not a grant. Pet publishes only
// its ephemeral verification key outside the socket directory in auto mode.
async function signed(command, ask) {
  const { request, event, expires, signature } = command
  if (typeof signature !== 'string' || !Number.isSafeInteger(expires)
      || expires <= Date.now() || expires > Date.now() + 2000) return false
  const folder = join(homedir(), 'Library/Application Support/local.pet.desktop')
  const directory = await lstat(folder)
  if (!directory.isDirectory() || directory.uid !== process.getuid() || (directory.mode & 0o022)) return false
  const path = join(folder, 'approval.pub')
  const info = await lstat(path)
  if (!info.isFile() || info.nlink !== 1 || info.uid !== process.getuid() || info.size !== 32 || (info.mode & 0o022)) return false
  const key = { kty: 'OKP', crv: 'Ed25519', x: (await readFile(path)).toString('base64url') }
  const message = Buffer.from(`pet-once:${request.toLowerCase()}:${event.toLowerCase()}:${ask.toLowerCase()}:${expires}`)
  return verify(null, message, { key, format: 'jwk' }, Buffer.from(signature, 'base64'))
}

// This adapter never registers an answerer ahead of native review. Inspection
// and grant are both tied to one UI event, live Session, native ask and socket.
export function approvalBridge(ctx, report, deliver) {
  const pending = liveAsks(ctx)
  const active = new Map()
  let candidates = new Map()

  function update(items) {
    candidates = items
    // Pin the first presentation even in off mode. Remounting an already
    // displayed native ask must not turn it into a new automatic decision.
    for (const [event, item] of items) {
      try {
        const pair = pending(item)
        if (pair) pair.event ??= event
      } catch { /* Missing tool registry: reminder only. */ }
    }
    for (const [event, ticket] of active) {
      const item = items.get(event)
      if (item?.id !== ticket.id || item.call !== ticket.call || item.name !== ticket.name) active.delete(event)
    }
  }

  async function handle(command) {
    const { id, request } = command
    const event = command.event.toLowerCase()
    const item = candidates.get(event)
    if (!item || item.id !== id) return
    if (command.signature !== undefined) {
      const ticket = active.get(event)
      if (!ticket?.info || ticket.request !== request || ticket.command || ticket.info.adviceOnly) return
      ticket.command = command
      if (!deliver({ request, event, ready: true })) {
        active.delete(event)
        report({ request, submitted: false })
      }
      return
    }
    if (active.has(event)) return
    const ticket = { ...item, request, until: Date.now() + 12000 }
    active.set(event, ticket)
    try {
      const pair = pending(item)
      if (!pair || pair.event !== event || pair.inspected) throw new Error()
      pair.inspected = true
      const info = await classify(ctx, pair)
      if (active.get(event) !== ticket) return
      if (info === manual || pending(item) !== pair) throw new Error()
      const { evidence, ...summary } = info
      Object.assign(ticket, { pair, info })
      report({ request, ask: pair.ask, summary })
    } catch {
      if (active.get(event) === ticket) report({ request, summary: manual })
    }
  }

  // The first response is only a notice. Recheck the live native request,
  // current key and file evidence at the desktop's one-shot claim boundary.
  async function claim(event, request) {
    const ticket = active.get(event)
    if (!ticket?.command || ticket.request !== request || ticket.claiming) return
    ticket.claiming = true
    try {
      const { command, pair, id, call, name } = ticket
      if (pending(ticket) !== pair || Date.now() >= ticket.until
          || JSON.stringify(ticket.info) !== JSON.stringify(await classify(ctx, pair))
          || !await signed(command, pair.ask) || pending(ticket) !== pair
          || active.get(event) !== ticket || command.expires <= Date.now()) throw new Error()
      return { id, call, name, event, request, expires: command.expires, once: true }
    } catch {
      if (active.get(event) === ticket) report({ request, submitted: false })
    } finally {
      if (active.get(event) === ticket) active.delete(event)
    }
  }
  return { handle, claim, update, disconnect: () => active.clear() }
}
