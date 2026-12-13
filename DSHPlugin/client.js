window.__ModuleLoader__.load({
  id: '@local/whale-pet',
  factory() {
    // DSH owns both pending interactions and acknowledgement of background turns.
    // Only track the current view's stop edge locally: DSH considers it already read.
    function tracker(ctx) {
      let previous = new Map()
      let acknowledged
      function snapshot() {
        const list = ctx.sessions.list.getSnapshot()
        const spaces = ctx.workspaces.list.getSnapshot()
        if (list.phase !== 'ready' || spaces.phase !== 'ready' || !ctx.connection.generation.getSnapshot()) return
        const status = ctx.uiSession.sessionStatus.getSnapshot()
        const archived = new Set(spaces.archivedSessionIds)
        const names = new Map()
        for (const space of spaces.items) {
          for (const id of space.sessionIds) names.set(id, space.title)
        }
        const current = new Map()
        const rows = []
        for (const id of list.ids) {
          const row = list.byId[id]
          if (!row || row.origin === 'subagent' || archived.has(id)) continue
          const state = status.get(id)
          const interaction = state?.pendingInteraction
          const pending = interaction?.review === undefined ? interaction : undefined
          const running = state?.running ?? row.running
          const old = previous.get(id)
          const main = row.retainedBy.mainView > 0
          let phase
          if (pending) {
            const approval = pending.kind === 'approval' || pending.kind === 'plan-review'
              || pending.questions?.[0]?.intent?.kind === 'approval'
            phase = approval ? 'approval' : 'question'
          } else if (running) {
            phase = 'running'
          } else if (state?.completionUnread || (main && (old?.running || old?.localEnd))) {
            phase = 'ended'
          } else continue
          // Never send the interaction itself, its key, paths, or any part of the conversation.
          const same = phase === old?.phase && old.key === pending?.key
          const event = same ? old.event : crypto.randomUUID()
          const localEnd = phase === 'ended' && main && !state?.completionUnread
          if (localEnd && acknowledged === event) continue
          current.set(id, { phase, event, running, localEnd, key: pending?.key })
          const workspace = names.get(id) || row.cwd?.split('/').filter(Boolean).pop() || '未分组'
          rows.push({ id, phase, event, workspace: label(workspace, 48), title: label(row.title || '未命名会话', 96) })
        }
        previous = current
        return rows
      }

      function navigate(command) {
        const { id, request, expires } = command
        let opened = false
        const row = ctx.sessions.list.getSnapshot().byId[id]
        if (expires > Date.now() && previous.has(id) && row && row.origin !== 'subagent'
            && !ctx.workspaces.list.getSnapshot().archivedSessionIds.includes(id)) {
          try {
            ctx.uiWorkspace.openSession(id)
            opened = ctx.sessions.retainInfo(id).getSnapshot().retainedBy.mainView > 0
            if (opened) acknowledged = previous.get(id)?.event
          } catch { /* Session was closed or the selection owner went away. */ }
        }
        return { request, opened }
      }
      return { snapshot, navigate }
    }

    function label(value, limit) {
      return Array.from(value.replace(/[\u0000-\u001f\u007f-\u009f\u202a-\u202e\u2066-\u2069]/gu, ' ').trim() || '—')
        .slice(0, limit).join('')
    }

    function connect(ctx) {
      const model = tracker(ctx)
      let stopped = false, scheduled = false, revision = 0
      let active, timer, previousBody, receipt
      const page = crypto.randomUUID()
      // The outstanding POST is also the return path for a click. A state change
      // replaces the wait immediately. No repeated Session reads over the wire.
      async function sync() {
        scheduled = false
        if (stopped) return
        const sessions = model.snapshot()
        if (!sessions) {
          active?.abort()
          active = undefined
          return
        }
        const body = JSON.stringify({ sessions, receipt })
        if (active && previousBody === body) return
        previousBody = body
        active?.abort()
        clearTimeout(timer)
        const controller = active = new AbortController()
        try {
          const response = await fetch('/api/whale-pet/sync', {
            method: 'POST', headers: { 'content-type': 'application/json' },
            body: JSON.stringify({ page, revision: ++revision, sessions, receipt }),
            signal: AbortSignal.any([controller.signal, AbortSignal.timeout(35000)]),
          })
          if (!response.ok) throw new Error('Bridge unavailable')
          const command = await response.json()
          if (stopped || active !== controller) return
          active = undefined
          if (command.request && receipt?.request !== command.request) receipt = model.navigate(command)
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
