import { createHash } from 'node:crypto'
import { lstat, realpath } from 'node:fs/promises'
import { homedir } from 'node:os'
import { basename, isAbsolute, relative, resolve } from 'node:path'

// Catalogued operations may be granted, not catalogued names. All real native
// asks can be scored; these seals pin the first-party 0.3.0-rc.1 definition
// shape and wrapper in addition to the live scoped definition identity.
const seals = new Map(Object.entries({
  plugin_manager: '4761fe6031b2dd1837b114c74c3da24db816e99dc67cc7dbe8a78071c5145e9a',
  job_list: '559388eacffc5fa83d0782737704a35c2d486362085821365a075477b9ee073d',
  list_agents: '4f6c015cea6b2f6615c86d38f65b9cd82e10e998b424815d363f044afdb53d19',
  read: 'f99ea51541aefa0bc12df6b4b90cce30f08d9c3a74e47dbe446b28404276e06b',
}))
const actions = new Set(['list_plugins', 'list_bundles', 'list_version_exemptions', 'install_bundle',
  'remove_bundle', 'set_bundle', 'set_plugin', 'set_version_exemption'])
const lists = new Set(['list_plugins', 'list_bundles', 'list_version_exemptions'])
const extensions = new Set('swift m mm h c cpp js jsx ts tsx java kt py go rb rs md txt'.split(' '))
const privateName = /secret|passw|pwd|credential|license.?key|cert|key|auth|cookie|token|private|wallet|login|identity|account|config|settings|\.env|密钥|密码|凭据|隐私/i
const privateText = /(?:^|[^a-z0-9])(?:pass(?:word|phrase|code)|secret|bearer|api[ _-]?key|access[ _-]?key|token|credential|private[ _-]?key|cookie|authorization|wallet|ssh)(?![a-z0-9])|(?:sk-|ghp_|github_pat_)[a-z0-9_-]{6,}|[a-z0-9+_-]{28,}|(?:\d[ -]?){9,}|密钥|密码|口令|验证码|令牌|凭据|私钥/i
const scriptText = /(?:^|\s)--[a-z]|(?:^|\s)(?:bash|zsh|sh|pwsh|node|python3?)\s+-[a-z]|^(?:export|import|function|const|eval|source|sudo|curl|wget|chmod|rm|scp)\s/i
const filenameText = /[\p{L}\p{N}_.-]+\.(?:swift|js|jsx|ts|tsx|json|toml|xml|py|go|rb|rs|md|txt|log|ini|[yc]fg|ya?ml|pdf|png|csv|zip)\b/iu
const safeProse = /^[\p{L}\p{M}\p{N} ,.!?;:()\[\]'’"“”‘’。，、；：？！（）「」《》·_-]+$/u
const knownMarks = new Set([...actions, 'plugin_manager', 'job_list', 'list_agents', 'read'])
export const toolName = /^[a-zA-Z0-9_.-]{1,100}$/
export const uuid = /^[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}$/i

function definitionMatches(d) {
  const seal = seals.get(d.name)
  return seal !== undefined && d.output?.schema !== undefined && typeof d.execute === 'function'
    && createHash('sha256').update(JSON.stringify([d.name, d.description, d.host,
      d.parameters, d.output.schema, Function.prototype.toString.call(d.execute)])).digest('hex') === seal
}

function argsSummary(exec, args) {
  if (!args || typeof args !== 'object' || Array.isArray(args)) return { operation: '无可核实的参数', risk: '操作参数无效或缺失' }
  const { name } = exec
  const has = (...keys) => keys.some(key => Object.hasOwn(args, key))
  const command = has('command', 'script', 'code', 'program') || /^(bash|pwsh|run_code|terminal)$/.test(name)
  const network = has('url', 'registry', 'remote', 'endpoint') || /^web_(?:fetch|search)$/.test(name)
  const writing = has('patch', 'new_string') || /^(?:write|edit|apply_patch|remove|delete|move)$/.test(name)
    || ['write', 'put', 'post', 'patch', 'delete'].includes(args.action) || ['PUT', 'POST', 'PATCH', 'DELETE'].includes(args.method)
  const permissions = has('enabled', 'policy', 'sandbox_permissions')
  const fields = [`参数 ${Object.keys(args).length} 项`]
  if (command) fields.push('执行命令或脚本，正文已隐藏')
  if (network) fields.push(writing ? '可能向外部服务写入，地址已隐藏' : '访问网络，地址已隐藏')
  if (writing && !network) fields.push('写入或修改目标，正文已隐藏')
  if (exec.host) fields.push('远端执行主机，地址已隐藏')
  if (['workspace-write', 'danger-full-access'].includes(args.sandbox_permissions)) fields.push(`申请 ${args.sandbox_permissions}`)
  else if (permissions) fields.push('涉及权限或配置')
  if (name === 'plugin_manager' && has('target')) fields.push('插件或插件包标识已隐藏')
  const paths = ['file_path', 'path', 'directory', 'cwd', 'workdir', 'destination', 'file', 'target']
    .filter(key => key !== 'target' || name !== 'plugin_manager')
    .map(key => args[key]).filter(value => typeof value === 'string' && value.length > 0 && value.length <= 1024)
  const sensitive = paths.some(path => privateName.test(path))
  if (paths.length) {
    const cwd = exec.agent.session.header.cwd
    const targets = new Set()
    for (const path of paths) {
      if (/^[a-z][a-z0-9+.-]*:|^\\/i.test(path)) { targets.add('外部或不明目标'); continue }
      if (!isAbsolute(cwd ?? '') || /[\\\x00-\x1f]/.test(path) || path.startsWith('~')) { targets.add('路径范围不明'); continue }
      const rel = relative(cwd, resolve(cwd, path))
      const ext = /\.([a-z]+)$/i.exec(path)?.[1].toLowerCase()
      const type = extensions.has(ext) && !privateName.test(path) ? ` .${ext} 文件` : ' 路径'
      targets.add(`${rel === '..' || rel.startsWith('../') || isAbsolute(rel) ? '工作区外' : '指向工作区内'}${type}`)
    }
    fields.push(`${[...targets].join('、')}（仅判断路径范围，未核实目标）`)
  }
  if (sensitive) fields.push('涉及疑似敏感文件或配置，名称已隐藏')
  const risk = command ? '执行命令或脚本' : writing && (network || exec.host) ? '可能向远端写入'
    : writing ? '写入、修改或删除文件' : permissions ? '修改权限或配置' : network ? '访问网络'
      : exec.host ? '在远端执行' : sensitive ? '涉及敏感文件或配置' : paths.length ? '本地目标未核实' : '操作影响不明确'
  return { operation: `${name}：${fields.join('；')}`, risk }
}

async function workspaceRead(ctx, exec, args) {
  const directory = ctx.get('workingDirectory')
  const session = exec.agent.session
  const offset = args.offset === undefined ? 1 : args.offset, limit = args.limit === undefined ? 2000 : args.limit
  if (Object.keys(args).some(key => !['file_path', 'offset', 'limit'].includes(key))
      || typeof args.file_path !== 'string' || !args.file_path || args.file_path.length > 1024
      || /[\\\x00-\x1f]/.test(args.file_path) || args.file_path.split('/').includes('..')
      || !directory || directory.host(session) || !Number.isSafeInteger(offset) || offset < 1 || offset > 1e7
      || !Number.isSafeInteger(limit) || limit < 1 || limit > 2000) return
  const cwd = directory.get(session)
  if (!isAbsolute(cwd) || cwd === '/' || cwd === homedir() || cwd !== session.header.cwd
      || cwd.split('/').some(part => part.startsWith('.') || part === 'Library')
      || /^\/(System|Library|Applications|private|etc|dev|usr|var|bin|sbin)(\/|$)/.test(cwd)) return
  const target = resolve(cwd, args.file_path)
  const path = relative(cwd, target)
  const ext = /\.([a-z]+)$/i.exec(path)?.[1].toLowerCase()
  if (!extensions.has(ext) || privateName.test(path) || isAbsolute(path)
      || path.split('/').some(part => !/^[a-z0-9_][a-z0-9_ .-]*$/i.test(part))) return
  // No file body is opened. A new identity or metadata invalidates a grant.
  if (await realpath(target) !== target) return
  const stat = await lstat(target)
  if (!stat.isFile() || stat.nlink !== 1 || stat.size > 512 * 1024) return
  const area = /^(docs?|tests?|src|sources)\//i.exec(path)?.[1].toLowerCase() ?? 'project'
  return { operation: `读取工作区 ${area} 中一个 .${ext} 文件；offset=${offset}, limit=${limit}；路径已隐藏`,
    evidence: [target, stat.dev, stat.ino, stat.size, stat.ctimeMs, stat.mtimeMs], aliases: [target, path, `./${path}`] }
}

export async function operationOf(ctx, pair) {
  const { exec, stage, audit, gate } = pair
  const { name, arguments: args } = exec
  const denial = `Auto review denied tool "${name}"`
  const referred = stage === 'pre' && (audit.reason === denial || audit.reason?.startsWith(`${denial}: `))
    || pair.state.denied.has(name)
  const action = name === 'plugin_manager' && actions.has(args?.action) ? args.action : undefined
  const description = argsSummary(exec, args)
  let risk = description.risk
  const info = { kind: name, stage, referred, ...(action === undefined ? {} : { action }), operation: description.operation }
  const canonical = !exec.host && !exec.definition.origin && definitionMatches(exec.definition)
  let low = false
  if (action) {
    const paging = action === 'list_plugins' || action === 'list_bundles'
    const offset = args.offset === undefined ? 0 : args.offset, limit = args.limit === undefined ? 25 : args.limit
    const page = paging && Number.isSafeInteger(offset) && offset >= 0 && Number.isSafeInteger(limit) && limit >= 1 && limit <= 100
    const valid = Object.keys(args).every(key => key === 'action' || (paging && (key === 'offset' || key === 'limit')))
      && (!paging || page)
    const expected = canonical && lists.has(action) && valid
      && `escalate sandbox to danger-full-access: plugin_manager ${JSON.stringify(args)}. Profile changes persist across sessions; installed Host code runs outside the workspace sandbox.`
    risk = action === 'install_bundle' ? '安装插件或执行安装脚本' : action === 'remove_bundle' ? '卸载插件包'
      : action === 'set_version_exemption' ? '修改插件权限与兼容豁免' : !lists.has(action) ? '写入插件启用状态'
        : '未核实插件查询的定义、参数或原生申请'
    low = !!expected && (stage === 'pre' || expected === audit.reason)
    const impact = low ? '已核实为本机只读查询，不安装插件或更改配置' : risk
    info.operation = `当前 DSH 配置：${action}${page ? `；offset=${offset}, limit=${limit}` : ''}；${impact}；${description.operation}`
    if (stage === 'execute' && canonical && audit.reason?.startsWith('escalate sandbox to danger-full-access: plugin_manager ')) {
      // The built-in reason echoes all arguments; never copy or parse that echo into the wire summary.
      info.justification = 'DSH 插件管理工具申请仅本次以完整访问权限运行。'
    }
  } else if (canonical && stage === 'pre' && name === 'read' && args) {
    const read = await workspaceRead(ctx, exec, args).catch(() => undefined)
    if (read) Object.assign(info, read)
    low = !!read
  } else if (canonical && stage === 'pre' && (name === 'job_list' || name === 'list_agents')) {
    low = !!args && Object.keys(args).length === 0
    if (low) info.operation = name === 'job_list' ? '列出此 DSH 会话的后台任务' : '列出此 DSH 会话的智能体树'
  }
  if (stage === 'pre' && audit.reason === undefined && gate.displayReason === undefined) {
    info.justification ??= 'DSH 原生策略请求在工具执行前确认。'
  } else if (referred) {
    info.justification = 'DSH 原生审核或此前的拒绝要求由你确认。'
  } else if (audit.reason !== undefined && info.justification === undefined) {
    info.justification = 'DSH 提供了审批理由，原文已隐藏。'
  }
  info.reason = referred ? 'DSH 原生审核转交或已拒绝' : !low ? risk
    : stage === 'pre' && (audit.reason !== undefined || gate.displayReason !== undefined) ? 'DSH 原生策略要求人工确认' : undefined
  return info
}

// Only reader-established owner prompts from the currently open turn are read,
// after the inspection proof. No tool result, attachment, assistant, injected
// instruction, or approval reason contributes text or authorization.
export async function userTask(pair, operation, current) {
  const { user, tooMany } = pair.state
  if (!user.length || tooMany) return { task: '', reliable: false }
  let lost = false, matchedTarget = false
  const output = []
  for (const seq of [...user]) {
    if (!current()) return { task: '', reliable: false }
    const [event] = await pair.exec.agent.session.readEvents(seq, seq + 1)
    const data = event?.data
    if (event?.type !== 'user/message' || data?.role !== 'user' || data?.source?.kind !== 'user'
        || data.source.principal !== undefined || typeof data.source.rpcId !== 'string' || !data.source.rpcId
        || !Array.isArray(data.content) || data.content.length > 12) return { task: '', reliable: false }
    for (const block of data.content) {
      if (block.type !== 'text' || typeof block.text !== 'string' || Buffer.byteLength(block.text) > 4200
          || /```|~~~|-----BEGIN|<[/]?(?:script|code|pre)/i.test(block.text)) { lost = true; continue }
      for (let line of block.text.split(/\r?\n/)) {
        // Preserve exact references to the checked file without exposing its name or path.
        for (const path of (operation.aliases ?? []).toSorted((a, b) => b.length - a.length)) {
          const literal = path.replace(/[.*+?^${}()|[\]\\]/g, '\\$&')
          line = line.replace(new RegExp('(^|[^\\w./:-])@?\x60?' + literal + '\x60?(?![\\w./:-])', 'gu'), (_, before) => {
            matchedTarget = true
            return `${before}[已核实的工作区文件]`
          })
        }
        line = line.replace(/`([a-zA-Z0-9_.-]+)`/g, (match, mark) => knownMarks.has(mark) ? mark : match)
          .replace(/^\s*(?:[-*]\s+)?/, '').trim()
        if (!line) continue
        if (!safeProse.test(line) || privateText.test(line) || scriptText.test(line) || filenameText.test(line)
            || Buffer.byteLength(line) > 900) { lost = true; continue }
        if (Buffer.byteLength([...output, line].join('\n')) > 3000) { lost = true; continue }
        output.push(line)
      }
    }
  }
  const task = output.join('\n')
  const specific = task && !/^(?:继续(?:吧|做|执行)?|接着做|好的?|可以|同意|确认|执行吧|照做|是的?|yes|ok(?:ay)?|continue|proceed|go ahead)[.!。！\s]*$/i.test(task)
  const targetKnown = !operation.aliases || (matchedTarget && task.includes('[已核实的工作区文件]'))
  return { task, reliable: !!specific && !lost && targetKnown }
}

export function workspaceShort(session) {
  const name = basename(session.header.cwd ?? '')
  if (name && !name.startsWith('.') && !privateName.test(name) && !privateText.test(name)
      && /^[\p{L}\p{M}\p{N} _.-]+$/u.test(name) && Buffer.byteLength(name) <= 256) return name
}
