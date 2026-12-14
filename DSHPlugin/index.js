import { execFile } from 'node:child_process'
import { lstat } from 'node:fs/promises'
import { createConnection } from 'node:net'
import { join } from 'node:path'
import { promisify } from 'node:util'
import { approvalBridge } from './approval.js'

export const inject = ['connection']
const uuid = /^[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}$/i
const order = ['approval', 'question', 'running', 'ended']

// Copy only the allowed metadata onto the socket, including for malformed clients.
function rowsOf(items) {
  if (!Array.isArray(items)) return
  const rows = [], ids = new Set(), events = new Set()
  for (const item of items) {
    if (!item || typeof item !== 'object') return
    const { id, title, workspace, phase, event } = item
    if (!order.includes(phase) || typeof event !== 'string' || !uuid.test(event)
        || typeof id !== 'string' || !id || Buffer.byteLength(id) > 256
        || typeof title !== 'string' || !title || Buffer.byteLength(title) > 512
        || typeof workspace !== 'string' || Buffer.byteLength(workspace) > 256
        || ids.has(id) || events.has(event.toLowerCase())) return
    const candidate = item.candidate
    const reviewable = phase === 'approval' && typeof candidate?.call === 'string'
      && candidate.call.length > 0 && candidate.call.length <= 256
      && typeof candidate.name === 'string' && /^[a-zA-Z0-9_.-]{1,100}$/.test(candidate.name)
    rows.push({ id, title, workspace, phase, event, reviewable: reviewable || undefined })
    ids.add(id)
    events.add(event.toLowerCase())
  }
  rows.sort((a, b) => order.indexOf(a.phase) - order.indexOf(b.phase))
  // Keep the highest priority rows inside Pet's 128 KiB frame budget.
  let remaining = 127 * 1024
  return rows.slice(0, 256).filter(row => (remaining -= Buffer.byteLength(JSON.stringify(row)) + 1) >= 0)
}

function frame(value) {
  const body = Buffer.from(JSON.stringify(value))
  const size = Buffer.alloc(4)
  size.writeUInt32BE(body.length)
  return Buffer.concat([size, body])
}

// Pet owns the socket and verifies the peer UID. Connect only inside the current
// macOS user's private directory, not a TMPDIR inherited from a tool invocation.
function petLink(directory, onCommand, onDisconnect) {
  let socket, connecting = false, retry, latest
  let delay = 250
  const path = join(directory, 'messages.sock')
  function reconnect() {
    if (!latest || retry) return
    retry = setTimeout(() => { retry = undefined; void connect() }, delay)
    delay = Math.min(delay * 2, 5000)
  }
  async function connect() {
    if (socket || connecting || !latest) return
    connecting = true
    try {
      const root = await lstat(directory)
      if (!root.isDirectory() || root.uid !== process.getuid() || (root.mode & 0o777) !== 0o700) return
      const info = await lstat(path)
      if (!info.isSocket() || info.uid !== process.getuid() || (info.mode & 0o777) !== 0o600 || !latest) return
      const stream = socket = createConnection(path)
      let buffer = Buffer.alloc(0)
      stream.on('connect', () => {
        if (socket !== stream || !latest) return stream.destroy()
        delay = 250
        stream.write(frame({ connectDSH: {} }))
        stream.write(latest)
      })
      stream.on('data', chunk => {
        if (socket !== stream) return
        buffer = Buffer.concat([buffer, chunk])
        while (buffer.length >= 4) {
          const size = buffer.readUInt32BE(0)
          if (!size || size > 2048) return stream.destroy()
          if (buffer.length < size + 4) break
          try {
            const command = JSON.parse(buffer.subarray(4, size + 4).toString())
            const { request, id } = command
            if (typeof request !== 'string' || !uuid.test(request) || typeof id !== 'string') return stream.destroy()
            if (command.event !== undefined && (typeof command.event !== 'string' || !uuid.test(command.event))) return stream.destroy()
            onCommand(command)
          } catch { return stream.destroy() }
          buffer = buffer.subarray(4 + size)
        }
      })
      stream.on('error', () => stream.destroy())
      stream.on('close', () => {
        if (socket !== stream) return
        socket = undefined
        onDisconnect()
        reconnect()
      })
    } catch { /* Pet may not be running. */ }
    finally {
      connecting = false
      if (!socket) reconnect()
    }
  }
  return {
    report(snapshot) {
      // A review result is not a snapshot to replay after reconnection.
      if (socket && !socket.connecting && !socket.destroyed && socket.writableLength < 256 * 1024) socket.write(frame(snapshot))
    },
    send(snapshot) {
      latest = frame(snapshot)
      if (!socket) { if (!retry) void connect(); return }
      if (socket.connecting || socket.destroyed) return
      if (socket.writableLength > 256 * 1024) socket.destroy()
      else socket.write(latest)
    },
    close() {
      clearTimeout(retry)
      retry = latest = undefined
      socket?.destroy()
      socket = undefined
    },
  }
}

export async function apply(ctx) {
  if (process.platform !== 'darwin') return
  const { stdout } = await promisify(execFile)('/usr/bin/getconf', ['DARWIN_USER_TEMP_DIR'], { timeout: 2000 })
  const directory = join(stdout.trim(), 'pet-messages-v1')
  let page, revision, waiting, pending, expire, closed = false
  let sessions = [], reviewProtocol
  const delivered = new Map()
  const reviews = approvalBridge(ctx, review => link.report({ sessions, review, reviewProtocol }),
    notice => !!waiting?.(notice))
  const link = petLink(directory, command => {
    if (!sessions.some(row => row.id === command.id)) return
    if (command.event !== undefined) { void reviews.handle(command); return }
    pending = { id: command.id, request: command.request, expires: Date.now() + 4000 }
    waiting?.()
  }, () => { reviews.disconnect(); delivered.clear() })

  function reset() {
    clearTimeout(expire)
    pending = undefined
    sessions = []
    reviews.update(new Map())
    delivered.clear()
    waiting?.()
    link.close()
  }

  // Existing authenticated /api transport, owner Peers only. One long-held
  // response carries a click, retried until that exact request is acknowledged.
  ctx.connection.fetch.register({
    path: '/api/whale-pet/sync', methods: ['POST'], requestBody: 'buffered',
    async fetch(request) {
      const payload = await request.json().catch(() => null)
      if (payload?.claim !== undefined) {
        if (closed || !page || page !== payload.page || request.signal.aborted || typeof payload.event !== 'string'
            || !uuid.test(payload.event) || typeof payload.claim !== 'string' || !uuid.test(payload.claim)) {
          return new Response(null, { status: 409 })
        }
        const grant = await reviews.claim(payload.event, payload.claim)
        if (!grant || closed || page !== payload.page || request.signal.aborted) return new Response(null, { status: 409 })
        delivered.set(grant.request, grant.expires)
        return Response.json(grant)
      }
      const rows = rowsOf(payload?.sessions)
      if (!rows || typeof payload.page !== 'string' || !uuid.test(payload.page)
          || !Number.isSafeInteger(payload.revision)) return new Response(null, { status: 400 })
      if (closed || request.signal.aborted || (page === payload.page && revision >= payload.revision)) {
        return new Response(null, { status: 409 })
      }
      if (page !== payload.page) {
        pending = undefined
        reviews.disconnect()
        delivered.clear()
      }
      page = payload.page
      revision = payload.revision
      sessions = rows
      reviewProtocol = payload.reviewProtocol === 1 ? 1 : undefined
      const candidates = new Map()
      const byId = new Map(payload.sessions.map(item => [item.id, item]))
      for (const { id, event, reviewable } of rows) {
        if (reviewable && reviewProtocol) {
          const { call, name } = byId.get(id).candidate
          candidates.set(event.toLowerCase(), { id, call, name })
        }
      }
      reviews.update(candidates)
      for (const [key, expires] of delivered) if (expires < Date.now()) delivered.delete(key)
      if (delivered.delete(payload.receipt?.request)) {
        link.report({ sessions, reviewProtocol, review: { request: payload.receipt.request, submitted: payload.receipt.submitted === true } })
      }
      let receipt
      if (pending && pending.request === payload.receipt?.request) {
        receipt = { request: pending.request, opened: payload.receipt.opened === true }
        pending = undefined
      }
      if (pending?.expires <= Date.now()) pending = undefined
      link.send({ sessions, receipt, reviewProtocol })
      clearTimeout(expire)
      expire = setTimeout(reset, 45000)
      waiting?.()
      if (pending) return Response.json(pending)
      return new Promise(resolve => {
        function finish(command) {
          clearTimeout(timer)
          request.signal.removeEventListener('abort', abort)
          waiting = undefined
          resolve(Response.json(command ?? pending ?? {}))
          return !request.signal.aborted
        }
        const abort = () => finish()
        const timer = setTimeout(finish, 18000)
        waiting = finish
        request.signal.addEventListener('abort', abort, { once: true })
      })
    },
  })
  ctx.effect(() => () => { closed = true; reset() }, 'whale-pet: private socket and navigation wait')
}
