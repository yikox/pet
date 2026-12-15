import { createHash, verify } from 'node:crypto'
import { constants } from 'node:fs'
import { lstat, open } from 'node:fs/promises'
import { homedir } from 'node:os'
import { join } from 'node:path'
import { operationOf, toolName, userTask, uuid, workspaceShort } from './approval-review.js'

function liveAsks(ctx) {
  const turns = new WeakMap()
 const sessionOf = exec => !exec.parent && exec.agent?.session.header.origin !== 'subagent' && exec.agent?.session
  function track(exec, state, stage, gate) {
    if (!state || typeof exec.name !== 'string' || !toolName.test(exec.name) || typeof exec.callId !== 'string'
        || !exec.callId || exec.callId.length > 256 || exec.signal.aborted) return
    if (state.calls.has(exec.callId)) { state.calls.set(exec.callId, null); return }
    const pair = { exec, definition: exec.definition, execute: exec.definition?.execute, args: exec.arguments, state, version: state.version, stage, gate }
    state.calls.set(exec.callId, pair)
    return pair
  }
  // Observe both native stages. Approval stays owned by the existing DSH pipeline and UI.
  ctx.on('tools/pre-execute', async (exec, next) => {
    const session = sessionOf(exec), state = turns.get(session)
    const version = state?.version
    const gate = await next()
    if (gate.kind === 'ask' && turns.get(session) === state && state?.version === version) track(exec, state, 'pre', gate)
    return gate
  }, { prepend: true })
  ctx.on('tools/execute', async (exec, next) => {
    const state = turns.get(sessionOf(exec))
    const pair = track(exec, state, 'execute')
    try { return await next() } finally {
      if (pair && state.calls.get(exec.callId) === pair) state.calls.delete(exec.callId)
    }
  }, { prepend: true })
  ctx.on('session/event', (session, event) => {
    if (session.header.origin === 'subagent') return
    if (event.type === 'turn/start') {
      turns.set(session, { calls: new Map(), asks: new Map(), seen: new Map(), user: [], recent: [], denied: new Set(), version: 0 })
      return
    }
    const state = turns.get(session)
    if (!state) return
    const data = event.data
    switch (event.type) {
      case 'turn/end': turns.delete(session); break
      case 'permission/preset':
      case 'approval/policy':
      case 'working-directory/change':
      case 'sandbox/mode': state.version++; break
      case 'user/message':
        if (event.surfaceOp === 'append' && data.role === 'user' && data.source?.kind === 'user') {
          if (state.user.length < 6) state.user.push(event.seq)
          else state.tooMany = true
          state.version++
        }
        break
      case 'approval/asked': {
        const pair = state.calls.get(data.callId)
        if (!pair) break
        // A second ask can follow pre -> execute on one callId. Repeated
        // indistinguishable asks or multiple outstanding asks fail closed.
        const previous = state.seen.get(data.callId)
        if (data.reason?.length > 128 * 1024) { state.calls.set(data.callId, null); break }
        const digest = hashReason('', data.reason)
        if (pair.audit || previous?.has(digest) || !uuid.test(data.id) || data.toolName !== pair.exec.name
            || (pair.stage === 'pre' && pair.gate.reason !== data.reason)) {
          state.calls.set(data.callId, null)
          break
        }
        if (previous) previous.add(digest)
        else state.seen.set(data.callId, new Set([digest]))
        pair.audit = data
        state.asks.set(data.id, pair)
        break
      }
      case 'approval/decided': {
        const pair = state.asks.get(data.id)
        if (!pair) break
        if (data.outcome === 'rejected') state.denied.add(pair.exec.name)
        if (state.calls.get(pair.exec.callId) === pair) state.calls.delete(pair.exec.callId)
        state.asks.delete(data.id)
        break
      }
    }
  })
  ctx.on('approval/request', (req, next) => {
    const pair = turns.get(req.agent?.session)?.calls.get(req.callId)
    if (pair?.audit && !pair.req && req.agent === pair.exec.agent && req.toolName === pair.exec.name
        && req.reason === pair.audit.reason && req.signal === pair.exec.signal) pair.req = req
    return next()
  }, { prepend: true })
  ctx.on('tools/result', (exec, result) => {
    const state = turns.get(sessionOf(exec))
    if (!state) return
    if (state.calls.get(exec.callId)?.exec === exec) state.calls.delete(exec.callId)
    if (toolName.test(exec.name)) {
      state.recent = [...state.recent.slice(-5), exec.name]
      if (['APPROVAL_REJECTED', 'AUTO_REVIEW_DENIED', 'SANDBOX_ESCALATION_REJECTED'].includes(result.error?.info?.code)) state.denied.add(exec.name)
    }
  })
  ctx.on('agent/inbox/inserted', ({ agent, message }) => {
    const state = turns.get(agent.session)
    if (state && message.source?.kind === 'user') state.version++
  })
  ctx.on('agent/disposed', ({ agent }) => { turns.delete(agent.session) })
  return (item, event) => {
    const agent = ctx.get('agents')?.get(item.id)
    const state = turns.get(agent?.session)
    const pair = state?.calls.get(item.call)
    const exec = pair?.exec
    if (!pair?.req || state.version !== pair.version || exec.agent !== agent || exec.name !== item.name
        || exec.signal !== pair.req.signal || exec.signal.aborted || !exec.definition || exec.arguments !== pair.args
        || exec.definition !== pair.definition || exec.definition.execute !== pair.execute
        || ctx.get('tools')?.get(item.name, agent) !== exec.definition
        || hashReason(event, pair.audit.reason) !== item.reasonProof) return
    pair.event ??= event
    return pair.event === event ? pair : undefined
  }
}

function hashReason(event, reason) {
  return createHash('sha256').update(JSON.stringify([event, reason ?? null])).digest('hex')
}

function fresh(expires) {
  const now = Date.now()
  return Number.isSafeInteger(expires) && expires > now && expires <= now + 2000
}

async function signed(command, ask) {
  const { request, event, expires } = command
  const proof = ask ? command.signature : command.inspectProof
  if (typeof proof !== 'string' || !/^[A-Za-z0-9+/]{86}==$/.test(proof) || !fresh(expires)) return
  const folder = join(homedir(), 'Library/Application Support/local.pet.desktop')
  const directory = await lstat(folder)
  if (!directory.isDirectory() || directory.uid !== process.getuid() || (directory.mode & 0o022)) return
  const path = join(folder, 'approval.pub')
  const file = await open(path, constants.O_RDONLY | constants.O_NOFOLLOW | constants.O_NONBLOCK)
  try {
    const info = await file.stat()
    if (!info.isFile() || info.nlink !== 1 || info.uid !== process.getuid() || info.size !== 32 || (info.mode & 0o022)) return
    const buffer = Buffer.alloc(32)
    if ((await file.read(buffer, 0, 32, 0)).bytesRead !== 32) return
    const current = await lstat(path)
    if (current.dev !== info.dev || current.ino !== info.ino || current.ctimeMs !== info.ctimeMs || !fresh(expires)) return
    const fingerprint = buffer.toString('base64url')
    const key = { kty: 'OKP', crv: 'Ed25519', x: fingerprint }
    const message = ask ? `pet-once:${request}:${event}:${ask.toLowerCase()}:${expires}` : `pet-inspect:${request}:${event}:${expires}`
    if (verify(null, Buffer.from(message), { key, format: 'jwk' }, Buffer.from(proof, 'base64'))) return fingerprint
  } finally { await file.close() }
}

export function approvalBridge(ctx, report, deliver) {
  const lookup = liveAsks(ctx)
  const active = new Map()
  let candidates = new Map(), generation = 0
  function pending(item, event) {
    try {
      const pair = lookup(item, event)
      if (pair) {
        pair.connection ??= generation
        if (pair.connection === generation) return pair
      }
    } catch { /* Unavailable or ambiguous scoped registry. */ }
  }
  function update(items) {
    candidates = items
    for (const [event, item] of items) pending(item, event)
    for (const [event, ticket] of active) {
      const item = items.get(event)
      if (item?.id !== ticket.id || item.call !== ticket.call || item.name !== ticket.name || item.reasonProof !== ticket.reasonProof) active.delete(event)
    }
  }
  function isCurrent(event, ticket) {
    return Date.now() < ticket.until && active.get(event) === ticket && pending(ticket, event) === ticket.pair
  }
  async function handle(command) {
    const { id, request, event } = command
    const item = candidates.get(event)
    if (!item || item.id !== id) return
    if (command.signature !== undefined) {
      const ticket = active.get(event)
      if (command.inspectProof !== undefined || !ticket?.eligible || ticket.request !== request || ticket.command || ticket.verifying) return
      ticket.verifying = true
      try {
        if (!isCurrent(event, ticket) || await signed(command, ticket.pair.audit.id) !== ticket.key || !isCurrent(event, ticket)) throw new Error()
        ticket.command = command
        if (!deliver({ request, event, ready: true })) throw new Error()
      } catch {
        if (active.get(event) === ticket) { active.delete(event); report({ request, submitted: false }) }
      }
      return
    }
    if (active.has(event) || command.inspectProof === undefined) return
    const connection = generation
    let ticket
    try {
      const key = await signed(command)
      if (!key || !fresh(command.expires) || generation !== connection || candidates.get(event) === undefined || active.has(event)) return
      const latest = candidates.get(event)
      if (latest.id !== id || latest.call !== item.call || latest.name !== item.name || latest.reasonProof !== item.reasonProof) return
      const pair = pending(item, event)
      if (!pair) { report({ request, summary: { kind: 'manual', reason: '无法核实原生审批与当前工具请求' } }); return }
      if (pair.inspected) return
      pair.inspected = true
      ticket = { ...item, pair, request, key, until: Date.now() + 12000 }
      active.set(event, ticket)
      const current = () => fresh(command.expires) && isCurrent(event, ticket)
      const info = await operationOf(ctx, pair)
      if (!current()) return
      const { task, reliable } = await userTask(pair, info, current)
      if (!current() || await signed(command) !== key || !current()) return
      const { evidence, aliases, ...summary } = info
      summary.reason ??= reliable ? undefined : '本轮用户指令缺失、不明确或已被过滤'
      Object.assign(summary, { adviceOnly: summary.reason !== undefined, task, workspace: workspaceShort(pair.exec.agent.session), recent: [...pair.state.recent] })
      ticket.operation = info.operation
      ticket.evidence = evidence
      ticket.eligible = !summary.adviceOnly
      if (report({ request, ask: pair.audit.id, summary }) !== true) ticket.eligible = false
    } catch {
      if (ticket && active.get(event) === ticket && fresh(command.expires)) report({ request, summary: { kind: 'manual', reason: '本机无法完成审批核验' } })
    }
  }
  async function claim(event, request) {
    const ticket = active.get(event)
    if (!ticket?.command || ticket.request !== request || ticket.claiming) return
    ticket.claiming = true
    try {
      const { command, pair, id, call, name } = ticket
      if (!isCurrent(event, ticket) || !fresh(command.expires)) throw new Error()
      const info = await operationOf(ctx, pair)
      if (info.reason !== undefined || info.operation !== ticket.operation || JSON.stringify(info.evidence) !== JSON.stringify(ticket.evidence)
          || await signed(command, pair.audit.id) !== ticket.key || !isCurrent(event, ticket) || !fresh(command.expires)) throw new Error()
      return { id, call, name, event, request, expires: command.expires, once: true }
    } catch {
      if (active.get(event) === ticket) report({ request, submitted: false })
    } finally {
      if (active.get(event) === ticket) active.delete(event)
    }
  }
  return { handle, claim, update, disconnect() { generation++; active.clear() } }
}
