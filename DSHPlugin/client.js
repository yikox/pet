window.__ModuleLoader__.load({
  id: '@local/whale-pet',
  factory() {
    const handoffMs = 400
    const reconnectMs = 3000

    function subagentChildren(list, archived) {
      const parents = new Map()
      const external = new Set()
      for (const [id, row] of Object.entries(list.byId)) {
        if (row.origin === 'subagent' && row.parentId) parents.set(id, row.parentId)
      }
      // Catalogs can arrive before summaries. A summary still owns its lineage,
      // and an ordinary (including side) Session is never an attached child.
      for (const [parentId, projection] of Object.entries(list.projectionsBySession ?? {})) {
        for (const child of projection.values.subagentCatalog ?? []) {
          const row = list.byId[child.id]
          if (row && (row.origin !== 'subagent' || (row.parentId && row.parentId !== parentId))) continue
          if (child.mode === 'external') external.add(child.id)
          else if (!parents.has(child.id)) parents.set(child.id, parentId)
        }
      }
      const children = new Map()
      for (const [id, parent] of parents) {
        if (archived.has(id) || external.has(id)) continue
        if (!children.has(parent)) children.set(parent, [])
        children.get(parent).push(id)
      }
      return children
    }

    function* mainSessions(list, names, children, previous) {
      for (const id of list.ids) {
        const row = list.byId[id]
        if (row && row.origin !== 'subagent') yield row
      }
      // DSH can unload a main session while a descendant keeps running.
      // Only retain a known root with both workspace and child membership.
      for (const [id, old] of previous) {
        if (!list.byId[id] && names.has(id) && children.has(id)) {
          yield { id, title: old.title, running: false }
        }
      }
    }

    function runningDescendants(id, children, byId, status) {
      // Each child has one parent, so only a link back to the root could loop.
      const direct = children.get(id)
      if (!direct) return 0
      const stack = direct.slice()
      let count = 0
      while (stack.length) {
        const child = stack.pop()
        if (child === id) continue
        if ((status.get(child)?.running ?? byId[child]?.running) === true) count++
        for (const next of children.get(child) ?? []) stack.push(next)
      }
      return count
    }

    // DSH owns pending interactions and reading marks. Pet additionally tracks
    // stops that DSH has already read or that happened after the root stopped.
    function tracker(ctx, schedule) {
      let previous = new Map()
      let acknowledged, generation
      let reconnectUntil = 0
      const settling = new Map()

      function cancelEnd(id) {
        clearTimeout(settling.get(id))
        settling.delete(id)
      }

      function clearEnds() {
        for (const id of settling.keys()) cancelEnd(id)
      }

      function awaitingEnd(id, now) {
        if (!settling.has(id)) {
          settling.set(id, setTimeout(() => {
            settling.set(id, undefined)
            schedule()
          }, Math.max(handoffMs, reconnectUntil - now)))
        }
        return settling.get(id) !== undefined
      }

      function snapshot() {
        const list = ctx.sessions.list.getSnapshot()
        const spaces = ctx.workspaces.list.getSnapshot()
        const connection = ctx.connection.generation.getSnapshot()
        if (list.phase !== 'ready' || spaces.phase !== 'ready' || !connection) {
          generation = undefined
          clearEnds()
          return
        }
        const now = Date.now()
        if (connection !== generation) {
          // A reconnect clears projection catalogs before refreshing the list,
          // even though its phase stays ready. Allow time to restore parent links.
          if (previous.size) reconnectUntil = now + reconnectMs
          generation = connection
          clearEnds()
        }
        const status = ctx.uiSession.sessionStatus.getSnapshot()
        const archived = new Set(spaces.archivedSessionIds)
        const children = subagentChildren(list, archived)
        const names = new Map()
        for (const space of spaces.items) {
          for (const id of space.sessionIds) names.set(id, space.title)
        }
        const current = new Map()
        const rows = []
        const fingerprints = []
        for (const row of mainSessions(list, names, children, previous)) {
          const id = row.id
          if (archived.has(id)) continue
          const state = status.get(id)
          const interaction = state?.pendingInteraction
          const settled = interaction?.kind === 'approval' && interaction.answerable === false
          const pending = !settled && interaction?.review === undefined ? interaction : undefined
          const old = previous.get(id)
          const main = row.retainedBy?.mainView > 0
          const count = runningDescendants(id, children, list.byId, status)
          const hadChildren = count > 0 || (old?.hadChildren === true && old.phase !== 'ended')
          const active = count > 0 || (state?.running ?? row.running)
          // The last child can stop just before its parent is woken. Keep the
          // row running through this gap, but never keep a stale child count.
          const running = active || (hadChildren && old?.running && awaitingEnd(id, now))
          if (settling.has(id) && (active || !running)) cancelEnd(id)
          if (acknowledged?.id === id) {
            // A delayed unread mark may race the click that opened this local end.
            if (!pending && !running && now < acknowledged.expires) continue
            acknowledged = undefined
          }
          const view = main ? 'main' : 'background'
          let phase
          if (pending) {
            const approval = pending.kind === 'approval' || pending.kind === 'plan-review'
              || pending.questions?.[0]?.intent?.kind === 'approval'
            phase = approval ? 'approval' : 'question'
          } else if (running) {
            phase = 'running'
          } else if (state?.completionUnread || hadChildren || (main && old?.running) || old?.localEnd === view) {
            phase = 'ended'
          } else continue
          // A plan, a question with approval intent and an actual tool approval
          // share the orange badge. Only the last can ever be a review candidate.
          const tool = pending?.kind === 'approval' && pending.sessionId === id && pending.answerable === true
            && typeof pending.answer === 'function' && typeof pending.callId === 'string'
            && typeof pending.toolName === 'string' && (pending.reason === undefined || typeof pending.reason === 'string') ? pending : undefined
          const same = phase === old?.phase && old.key === pending?.key && old.tool === tool && old.reason === tool?.reason
            && (!tool || old.connection === connection)
          const event = same ? old.event : crypto.randomUUID()
          const presentation = same ? old.presentation : tool && fingerprint(tool, event)
          if (presentation?.pending) fingerprints.push(presentation.pending)
          // DSH may have read the root before its last child finished. Keep a
          // Pet-only end until the view changes or DSH supplies its own mark.
          const localEnd = phase === 'ended' && !state?.completionUnread ? view : undefined
          const title = label(row.title || '未命名会话', 96)
          current.set(id, { phase, event, running, hadChildren, localEnd, title, key: pending?.key, tool, connection, reason: tool?.reason, presentation })
          const workspace = names.get(id) || row.cwd?.split('/').filter(Boolean).pop() || '未分组'
          const prefix = count ? `${count} 个子智能体${pending ? '运行中' : ''} · ` : ''
          rows.push({ id, phase, event, workspace: label(workspace, 48), title: prefix ? label(prefix + title, 96) : title,
            // Bind this exact native prompt without echoing its arguments/reason to the bridge.
            candidate: presentation?.reasonProof && { name: tool.toolName, call: tool.callId, reasonProof: presentation.reasonProof } })
        }
        for (const id of settling.keys()) {
          if (!current.has(id)) cancelEnd(id)
        }
        previous = current
        return { rows, fingerprints }
      }

      function navigate(command) {
        const { id, request, expires } = command
        let opened = false
        const row = ctx.sessions.list.getSnapshot().byId[id]
        const spaces = ctx.workspaces.list.getSnapshot()
        if (expires > Date.now() && previous.has(id) && row?.origin !== 'subagent'
            && !new Set(spaces.archivedSessionIds).has(id) && (row || spaces.items.some(space => space.sessionIds.includes(id)))) {
          try {
            ctx.uiWorkspace.openSession(id)
            opened = ctx.sessions.retainInfo(id).getSnapshot().retainedBy.mainView > 0
            if (opened && previous.get(id)?.localEnd) {
              previous.delete(id)
              acknowledged = { id, expires }
            }
          } catch { /* Session was closed or the selection owner went away. */ }
        }
        return { request, opened }
      }
      // A queued notification is not authority: only the immediately claimed,
      // Host-verified one-shot policy can settle the original presentation.
      async function submit({ id, event, request, expires, call, name }) {
        const item = previous.get(id)
        const tool = item?.tool
        const live = ctx.uiSession.sessionStatus.getSnapshot().get(id)?.pendingInteraction
        const row = ctx.sessions.list.getSnapshot().byId[id]
        let submitted = false
        if (tool && live === tool && item.event === event && item.key === tool.key
            && item.presentation?.reasonProof && tool.reason === item.reason
            && item.connection === ctx.connection.generation.getSnapshot() && row && row.origin !== 'subagent'
            && !new Set(ctx.workspaces.list.getSnapshot().archivedSessionIds).has(id)
            && tool.sessionId === id && tool.callId === call && tool.toolName === name
            && tool.kind === 'approval' && tool.review === undefined && tool.answerable === true
            && Number.isSafeInteger(expires) && expires > Date.now() && expires <= Date.now() + 2000) {
          try {
            await tool.answer('allowed-once')
            submitted = true
          } catch { /* The user or the Host already settled this exact request. */ }
        }
        return { request, submitted }
      }
      return { snapshot, navigate, submit, clearEnds }
    }

    function fingerprint(tool, event) {
      const result = {}
      if (tool.reason?.length > 128 * 1024 || !crypto.subtle) return result
      // Publish each presentation once, after hashing has completed or failed.
      // A timed-out fingerprint stays reminder-only for this presentation.
      let timer
      const deadline = new Promise(resolve => { timer = setTimeout(resolve, 100) })
      result.pending = Promise.race([deadline, Promise.resolve().then(() => {
        const data = new TextEncoder().encode(JSON.stringify([event, tool.reason ?? null]))
        return crypto.subtle.digest('SHA-256', data)
      })]).then(digest => {
        if (digest) result.reasonProof = Array.from(new Uint8Array(digest), n => n.toString(16).padStart(2, '0')).join('')
      }).catch(() => {}).finally(() => { clearTimeout(timer); result.pending = undefined })
      return result
    }

    function label(value, limit) {
      return Array.from(value.replace(/[\u0000-\u001f\u007f-\u009f\u202a-\u202e\u2066-\u2069]/gu, ' ').trim() || '—')
        .slice(0, limit).join('')
    }

    function connect(ctx) {
      const model = tracker(ctx, schedule)
      let stopped = false, scheduled = false, submitting = false, revision = 0
      let active, timer, previousBody, receipt, hashing
      const page = crypto.randomUUID()
      // The outstanding POST is also the return path for a click. A state change
      // replaces the wait immediately. No repeated Session reads over the wire.
      async function sync() {
        scheduled = false
        if (stopped || submitting || hashing) return
        const snapshot = model.snapshot()
        if (!snapshot) {
          active?.abort()
          active = undefined
          return
        }
        if (snapshot.fingerprints.length) {
          hashing = true
          await Promise.all(snapshot.fingerprints)
          hashing = false
          schedule()
          return
        }
        const sessions = snapshot.rows
        const body = JSON.stringify({ sessions, receipt })
        if (active && previousBody === body) return
        previousBody = body
        active?.abort()
        clearTimeout(timer)
        const controller = active = new AbortController()
        try {
          const response = await fetch('/api/whale-pet/sync', {
            method: 'POST', headers: { 'content-type': 'application/json' },
            body: JSON.stringify({ page, revision: ++revision, sessions, receipt, reviewProtocol: 2 }),
            signal: AbortSignal.any([controller.signal, AbortSignal.timeout(35000)]),
          })
          if (!response.ok) throw new Error('Bridge unavailable')
          const command = await response.json()
          if (stopped || active !== controller) return
          if (command.request && receipt?.request !== command.request) {
            if (command.ready === true) {
              const claimed = await fetch('/api/whale-pet/sync', {
                method: 'POST', headers: { 'content-type': 'application/json' },
                body: JSON.stringify({ page, claim: command.request, event: command.event }),
                signal: AbortSignal.any([controller.signal, AbortSignal.timeout(1500)]),
              })
              const grant = claimed.ok ? await claimed.json() : undefined
              if (stopped || active !== controller) return
              if (grant?.once === true && grant.request === command.request && grant.event === command.event) {
                // Include the receipt in the same snapshot as the settlement.
                submitting = true
                try { receipt = await model.submit(grant) } finally { submitting = false }
              }
            } else if (command.once === undefined) receipt = model.navigate(command)
          }
          if (stopped || active !== controller) { if (!stopped) schedule(); return }
          active = undefined
          schedule()
        } catch {
          if (stopped || active !== controller) return
          active = undefined
          timer = setTimeout(schedule, 3000)
        }
      }
      function schedule() {
        if (stopped || scheduled) return
        scheduled = true
        queueMicrotask(sync)
      }
      const sources = [ctx.uiSession.sessionStatus, ctx.sessions.list, ctx.workspaces.list, ctx.connection.generation]
      const off = sources.map(source => source.subscribe(schedule))
      schedule()
      return () => {
        stopped = true
        for (const dispose of off) dispose()
        model.clearEnds()
        clearTimeout(timer)
        active?.abort()
      }
    }

    return {
      inject: ['connection', 'sessions', 'workspaces', 'uiSession', 'uiSession.sessionStatus', 'uiWorkspace'],
      apply(ctx) {
        // An ordinary web tab must never compete with the desktop window for clicks.
        if (location.protocol !== 'dsh-app:' || location.hostname !== 'app') return
        ctx.effect(() => connect(ctx), 'whale-pet: desktop session status and navigation')
      },
    }
  },
})
