// docs/sync-protocol.md 的参考实现，用来生成两边共用的样本。
//   node reference.mjs          重新生成
//   node reference.mjs --check  只核对，不一致时退出码为 1
// 不依赖任何第三方包。应用不使用这个文件。
import crypto from 'node:crypto'
import fs from 'node:fs'
import path from 'node:path'
import zlib from 'node:zlib'

const here = path.dirname(new URL(import.meta.url).pathname)
const sha = (...parts) => crypto.createHash('sha256').update(Buffer.concat(parts.map(p => Buffer.from(p)))).digest()
const hex = b => Buffer.from(b).toString('hex')
const id = (...lines) => hex(sha(lines.join('\n')))
const by = (...keys) => (a, b) => { for (const k of keys) { const x = k(a), y = k(b); if (x < y) return -1; if (x > y) return 1 } return 0 }

// MARK: 一、标识
const deviceID = (hardware, user) => id('pulsebar-device-v1', hardware.toLowerCase(), user).slice(0, 32)
const accountKey = (provider, site, account) => id('pulsebar-account-v1', provider, site, account)
const sourceRef = (device, local) => ['claude', 'codex', 'agy', 'copilot', 'kimi', 'opencode'].includes(local) ? local : id('pulsebar-source-v1', device, local).slice(0, 16)
// 日志里没有现成的、能直接外传的请求 ID 时，两端要算出相同的。
const copilotRequest = (session, sequence) => id('pulsebar-copilot-v1', session, String(sequence)).slice(0, 32)
const requestByTime = ({ time, input, output, cacheRead, cacheWrite }) => [time, input, output, cacheRead, cacheWrite].join(':')
const groupTag = key => id('pulsebar-group-v1', hex(key)).slice(0, 16)

// MARK: 二、三、同步码和加密通道
const alphabet = '0123456789ABCDEFGHJKMNPQRSTVWXYZ'
const newCode = bytes => [...bytes].map(b => alphabet[b & 31]).join('') // 16 个随机字节
const normalize = text => text.toUpperCase().replace(/[\s-]/g, '').replace(/O/g, '0').replace(/[IL]/g, '1')
const groupKey = code => Buffer.from(crypto.hkdfSync('sha256', Buffer.from(normalize(code)), 'pulsebar-sync-v1', 'group', 32))
const hkdf = (ikm, salt, info) => { const k = Buffer.from(crypto.hkdfSync('sha256', ikm, salt, info, 64)); return [k.subarray(0, 32), k.subarray(32)] }
function frame(key, counter, json) {
  const plain = zlib.deflateRawSync(Buffer.from(JSON.stringify(json)))
  const length = Buffer.alloc(4), nonce = Buffer.alloc(12)
  length.writeUInt32BE(plain.length + 16); nonce.writeBigUInt64BE(BigInt(counter), 4)
  const c = crypto.createCipheriv('aes-256-gcm', key, nonce); c.setAAD(length)
  return Buffer.concat([length, c.update(plain), c.final(), c.getAuthTag()])
}

// MARK: 七、合并规则
const tokens = e => e.input + e.output + e.cacheRead + e.write5m + e.write1h
const native = { claude: 'claude', codex: 'codex', agy: 'agy' }

// builtIn：自动发现的来源（含 WSL）和它的工具种类。
// scope：{ device } 看某一台，{ links: ['设备 来源'] } 看某张卡，都没有就是全部；until 只算这之前的请求。
function mergeUsage(devices, { device: only, links, until = Infinity } = {}) {
  const kept = new Map()
  for (const { device, disabled = [], builtIn, events } of devices) {
    if (only && device !== only) continue
    for (const e of events) {
      if (disabled.includes(e.source) || links && !links.includes(`${device} ${e.source}`)) continue
      const key = JSON.stringify(builtIn[e.source] ? [builtIn[e.source], e.id] : [e.source, e.id, device])
      const old = kept.get(key)
      if (!old || tokens(e) > tokens(old.e) || tokens(e) === tokens(old.e) && `${device} ${e.source}` < `${old.device} ${old.e.source}`) kept.set(key, { device, e })
    }
  }
  const share = {}
  let requests = 0
  for (const { device, e } of kept.values()) if (e.ts < until) { requests++; share[device] = (share[device] ?? 0) + tokens(e) }
  return { requests, tokens: Object.values(share).reduce((a, b) => a + b, 0), share: Object.fromEntries(Object.entries(share).sort()) }
}

const member = r => `${r.device} ${r.ref}`
const week = 604800, minute = 60_000, hour = 60 * minute, hold = 16 * minute, skew = 5 * minute
const tolerance = d => !(d > 0 && d < Infinity) ? 6 * hour : d <= 12 * 3600 ? hour / 3 : d <= 36 * 3600 ? 2 * hour : 6 * hour
const isMoney = r => r.series.startsWith('balance:')
const groupOf = r => isMoney(r) ? r.series.split(':').slice(0, 2).join(':') : r.series
const strip = ({ device, ref, ...r }) => r

// 接力：几台机器看的是同一份额度，各自看到的先后次序都是对的，交错在一起才会排反。
// 所以一段时间只用一个来源的记录，它停了才换另一个接上。
// now：晚于现在的先不显示。
function mergeSamples(rows, now = Infinity) {
  const out = []
  for (const group of [...new Set(rows.map(groupOf))]) out.push(...relay(rows.filter(r => groupOf(r) === group), now))
  return out.sort(by(r => r.series, r => r.first))
}
function relay(rows, now) {
  // 每个来源一直在看的时间段，中间最多隔一个保留期。
  const stretches = []
  for (const w of [...new Set(rows.map(member))].sort()) {
    let s
    for (const r of rows.filter(r => member(r) === w).sort(by(r => r.first, r => r.series))) {
      if (s && r.first - s.end <= hold) { s.end = Math.max(s.end, r.last); s.rows.push(r) } else stretches.push(s = { w, start: r.first, end: r.last, rows: [r] })
    }
  }
  for (const s of stretches) s.spans = spansOf(s.rows)
  const out = []
  // before：已经用上的读数，跨过交接也留着。
  let end = -Infinity
  const before = []
  for (;;) {
    // 已经在看的里面挑看得最久的；没有就等最早开始的那个。
    const next = stretches.filter(s => s.end > end).sort(by(s => Math.max(s.start, end), s => -s.end, s => s.w))[0]
    if (!next) return out
    const used = next.spans.find(s => s.to > end && !(s.to <= end + skew && before.length && stale(s, before)))
    // 整段都是旧读数：当它没有。
    if (!used) { stretches.splice(stretches.indexOf(next), 1); continue }
    const from = Math.max(used.from, end + 1), last = next.spans.findLast(s => s.from <= now)
    if (last && from <= now) {
      const to = Math.min(last.to, now)
      for (const r of next.rows) if (r.last >= from && r.first <= to) out.push({ ...strip(r), first: Math.max(r.first, from), last: Math.min(r.last, to) })
    }
    end = next.end
    before.push(...next.spans.slice(next.spans.indexOf(used)))
  }
}
// 一次读数里的几行要一起看。把行还原成一段段读数：每段从头到尾读到的都是 state。
// 行只在连续看到时才延长，所以相邻两个端点上在场的行相同，才说明中间也一样；不同就是两次读数之间，那时没有读数。
function spansOf(rows) {
  const spans = []
  for (const t of [...new Set(rows.flatMap(r => [r.first, r.last]))].sort((a, b) => a - b)) {
    const state = rows.filter(r => r.first <= t && r.last >= t), last = spans.at(-1)
    if (last && last.state.length === state.length && last.state.every(r => state.includes(r))) last.to = t
    else spans.push({ from: t, to: t, state })
  }
  return spans
}
// 时钟有误差，刚接手的几分钟里可能还在报上一段已经经过的旧读数：落在最近 5 分钟用过的读数的范围里，又不等于最后用的那个。
function stale({ from, state }, before) {
  const recent = before.filter(s => s.to >= from - skew).map(s => order(s.state, state))
  return order(before.at(-1).state, state) !== 0 && recent.some(n => n <= 0) && recent.some(n => n >= 0)
}
// 周期靠后的在后，同一周期比百分比；余额比各项之和。只有一个有重置时间的，不知道是不是同一周期，比不出先后（NaN）。
function order(a, b) {
  if (isMoney(a[0])) return sum(a) - sum(b)
  const [x, y] = [a[0], b[0]]
  if ((x.resetsAt === null) !== (y.resetsAt === null)) return NaN
  return x.resetsAt !== null && Math.abs(x.resetsAt - y.resetsAt) > tolerance(x.duration) ? x.resetsAt - y.resetsAt : x.value - y.value
}
const sum = rows => rows.reduce((n, r) => n + r.value, 0)

const isShort = c => c.duration > 0 && c.duration <= 86400 || c.window === '5h' || c.window.endsWith('-5h')
// 应用里已有的周期累计规则（QuotaCycleProgress），这里只为生成样本照写一份。
function replay(rows) {
  const out = []
  for (const r of rows) {
    const used = Math.max(0, r.value), p = out.at(-1), duration = r.duration ?? p?.duration, falls = p && p.used - used >= 10
    const same = p && (p.resetsAt !== null && r.resetsAt !== null
      ? Math.abs(r.resetsAt - p.resetsAt) <= tolerance(duration) || r.resetsAt < p.resetsAt && r.first < r.resetsAt && p.resetsAt - r.resetsAt < (duration ?? week) * 500
      : p.resetsAt !== null ? !(r.first > p.resetsAt - 2 * minute && falls) && r.first < p.resetsAt + 2 * minute
      : r.resetsAt !== null ? (duration > 0 ? p.first >= r.resetsAt - duration * 1000 - tolerance(duration) : r.resetsAt > p.first)
      : !(duration > 0 && r.first - p.first >= duration * 1000) && !(falls && r.first - p.first >= 24 * hour))
    if (!same) { out.push({ first: r.first, last: r.last, resetsAt: r.resetsAt, duration: r.duration, used, top: used, peak: used, base: 0, resets: 0, total: used }); continue }
    if (falls) { p.base += Math.max(p.top, p.used); p.top = used; p.resets++ } else p.top = Math.max(p.top, used)
    Object.assign(p, { used, last: r.last, resetsAt: r.resetsAt ?? p.resetsAt, duration, peak: Math.max(p.peak, used), total: p.base + p.top })
  }
  return out
}

// samples：各个来源的变化点。5 小时窗口没有。
function mergeCycles(rows, samples = []) {
  // 同一个窗口 ID 的时长可能变过（Codex 的主窗口从每周变成 5 小时），短周期和长周期各算各的。
  const kinds = [...new Set(rows.map(r => r.window))].sort().flatMap(window => [false, true].map(short => [window, short]))
  return kinds.flatMap(([window, short]) => {
    const points = short ? [] : samples.filter(r => r.series === window)
    // 有变化点的时间，周期由接力后的曲线重放得出。
    const out = replay(mergeSamples(points)).map(c => ({ ...c, who: new Set(), closed: false }))
    // 变化点没有从头盖住的记录：升级前的，或者短窗口的（短窗口不记变化点；同一个窗口的时长可能变过）。同一轮取最大的，不能相加，它们看的是同一份额度。
    const covered = c => points.some(r => member(r) === member(c) && r.first <= c.first)
    for (const c of rows.filter(r => r.window === window && isShort(r) === short).sort(by(c => c.first, member, c => c.id))) {
      if (covered(c)) continue
      const s = out.findLast(s => !s.who.has(member(c)) && sameCycle(s, c))
      if (!s) { out.push({ ...c, who: new Set([member(c)]) }); continue }
      s.who.add(member(c))
      Object.assign(s, { resetsAt: later(s.resetsAt, c.resetsAt), duration: s.duration ?? c.duration, first: Math.min(s.first, c.first), last: Math.max(s.last, c.last),
        total: Math.max(s.total, c.total), peak: Math.max(s.peak, c.peak), resets: Math.max(s.resets, c.resets), closed: s.closed || c.closed })
    }
    out.sort(by(finish, c => c.first))
    let reached = -Infinity
    return out.map((c, i) => {
      const closed = c.closed || i < out.length - 1, begin = Math.max(start(c), reached)
      reached = Math.max(reached, finish(c))
      const { resetsAt, duration, first, last, total, peak, resets } = c
      return { window, resetsAt, duration: duration ?? null, first, last, total, peak, resets,
        closed, incomplete: closed && !isShort({ window, duration }) && total < 99 && resetsAt !== null && resetsAt - last > 36 * hour, tokens: [begin, Math.max(begin, finish(c))] }
    })
  })
}
const later = (a, b) => a === null ? b : b === null ? a : Math.max(a, b)
const start = c => c.resetsAt !== null && c.duration > 0 ? c.resetsAt - c.duration * 1000 : c.first
const finish = c => c.resetsAt ?? c.last
// 两台记下的是不是同一轮。都有重置时间就比它；有一个没有，看记录的时间在不在那一轮里；都没有，看时间是否重叠。
function sameCycle(s, c) {
  if (s.resetsAt !== null && c.resetsAt !== null) return Math.abs(s.resetsAt - c.resetsAt) <= tolerance(Math.min(s.duration ?? Infinity, c.duration ?? Infinity))
  if (s.resetsAt === null && c.resetsAt === null) return s.first <= c.last && c.first <= s.last
  const [known, other] = s.resetsAt !== null ? [s, c] : [c, s]
  return other.first >= start(known) && other.first < known.resetsAt
}

function mergeAccounts(local, sources) {
  const groups = new Map()
  for (const s of sources) {
    const key = s.account ? `${s.provider} ${s.account}` : `${s.device} ${s.ref}`
    groups.set(key, [...groups.get(key) ?? [], s])
  }
  return [...groups.values()].map(g => {
    const mine = [...g].sort(by(s => s.device !== local, s => s.device, s => s.ref))
    const best = [...mine].sort((a, b) => (b.at ?? -1) - (a.at ?? -1))[0]
    const cards = [...mine].sort((a, b) => (b.resetsAt ?? -1) - (a.resetsAt ?? -1))[0]
    return {
      members: mine.map(s => [s.device, s.ref]), result: best.at === null ? null : [best.device, best.ref], resets: cards.resetsAt === null ? null : [cards.device, cards.ref],
      title: mine.find(s => s.device === local && s.title)?.title ?? best.title,
      links: [...new Set(g.flatMap(s => s.links.map(l => `${s.device} ${l}`)))].sort(),
    }
  }).sort(by(c => c.members[0].join(' ')))
}

// MARK: 样本
const files = {}
const device = deviceID('ABCDEF00-1111-2222-3333-444455556666', '501')
files['identity.json'] = {
  device: [
    { hardware: 'ABCDEF00-1111-2222-3333-444455556666', user: '501', id: device },
    { hardware: '0f0e0d0c-0b0a-0908-0706-050403020100', user: 'S-1-5-21-1-2-3-1001', id: deviceID('0f0e0d0c-0b0a-0908-0706-050403020100', 'S-1-5-21-1-2-3-1001') },
  ],
  account: [
    ['claude', '', '11111111-2222-3333-4444-555555555555/66666666-7777-8888-9999-000000000000'], ['codex', '', 'user-abc/acct-def'], ['grokbot', '', 'user_01ABC'],
    ['glm', 'china', 'example.key'], ['glm', 'international', 'example.key'], ['deepseek', '', 'sk-example'], ['antigravity', '', 'someone@example.com'],
  ].map(([provider, site, account]) => ({ provider, site, account, key: accountKey(provider, site, account) })),
  source: ['claude', 'codex', 'agy', 'claude@Ubuntu/someone', '2B1F6C1E-0000-4000-8000-000000000001'].map(local => ({ device, local, ref: sourceRef(device, local) })),
  // 新加的来源：编号固定，不哈希；请求 ID 见协议第一节。
  request: [
    ...[['0b6f8f0e-6a3c-4f0e-9d53-2f3f4f1f0c11', 1], ['0b6f8f0e-6a3c-4f0e-9d53-2f3f4f1f0c11', 12]]
      .map(([session, sequence]) => ({ source: sourceRef(device, 'copilot'), log: { session, sequence }, id: copilotRequest(session, sequence) })),
    ...[{ time: 1797760800302, input: 10, output: 5, cacheRead: 13312, cacheWrite: 0 }].map(log => ({ source: sourceRef(device, 'kimi'), log, id: requestByTime(log) })),
    ...[{ time: 1797760801000, input: 10, output: 14, cacheRead: 300, cacheWrite: 20 }].map(log => ({ source: sourceRef(device, 'opencode'), log, id: requestByTime(log) })),
  ],
}

const code = newCode(sha('fixture code').subarray(0, 16)), group = groupKey(code), C = sha('fixture client random'), S = sha('fixture server random')
const [up, down] = hkdf(group, Buffer.concat([C, S]), 'pulsebar-session-v1')
const messages = [
  { from: 'client', counter: 0, json: { hello: { v: 1, id: device, name: 'MacBook', os: 'macos', app: '0.1.0', now: 1800000000000 } } },
  { from: 'server', counter: 0, json: { hello: { v: 1, id: 'f'.repeat(32), name: '台式机', os: 'windows', app: '0.1.0', now: 1800000000123 } } },
  { from: 'client', counter: 1, json: { pull: { state: null, usage: { store: null, after: 0 }, history: { store: null, after: 0 } } } },
]
files['channel.json'] = {
  note: '压缩结果可以和样本不同；要求能解开这些帧，并且自己加密的帧能用同一套密钥解开。',
  code, accepted: [code.match(/.{4}/g).join('-'), ` ${code.toLowerCase()} `, code.replaceAll('0', 'o').replaceAll('1', 'l')], groupKey: hex(group), groupTag: groupTag(group),
  clientRandom: hex(C), serverRandom: hex(S), clientKey: hex(up), serverKey: hex(down),
  frames: messages.map(m => ({ ...m, bytes: hex(frame(m.from === 'client' ? up : down, m.counter, m.json)) })),
}
if (files['channel.json'].accepted.some(c => normalize(c) !== code)) throw new Error('同步码的几种写法没有归一')

const ev = (source, id, input, output = 0, cacheRead = 0, write5m = 0, write1h = 0, ts = 1000) => ({ source, id, ts, input, output, cacheRead, write5m, write1h })
const copied = [{ device: 'b', events: [ev('claude', '1', 10), ev('claude', '2', 5)] }, { device: 'a', events: [ev('claude', '1', 10)] }]
const wsl = sourceRef(device, 'claude@Ubuntu/someone')
const usageCases = [
  ['两台各用各的', [{ device: 'a', events: [ev('claude', '1', 10, 1)] }, { device: 'b', events: [ev('claude', '2', 20, 2, 3, 4, 5)] }]],
  ['日志被拷贝过，同一请求只算一次，归设备 ID 小的', copied],
  ['单看一台：不和别的机器去重', copied, { device: 'b' }],
  ['看某张卡：先定范围再去重，不能因为归了另一台就丢掉', copied, { links: ['b claude'] }],
  ['关掉的来源不参加去重', [{ device: 'a', disabled: ['claude'], events: [ev('claude', '1', 10)] }, { device: 'b', events: [ev('claude', '1', 10)] }]],
  ['同一请求取 token 多的一份', [{ device: 'a', events: [ev('codex', '1', 10)] }, { device: 'b', events: [ev('codex', '1', 10, 7)] }]],
  ['先去重再按时间筛', [{ device: 'a', events: [ev('codex', '1', 10, 0, 0, 0, 0, 900)] }, { device: 'b', events: [ev('codex', '1', 12, 0, 0, 0, 0, 1100)] }], { until: 1000 }],
  ['来源不同，请求 ID 相同也不是同一个', [{ device: 'a', events: [ev('claude', '1', 10)] }, { device: 'b', events: [ev('codex', '1', 10)] }]],
  ['自定义来源不跨机器去重', [{ device: 'a', events: [ev('0123456789abcdef', '1', 10)] }, { device: 'b', events: [ev('0123456789abcdef', '1', 10)] }]],
  ['WSL 是自动发现的，按工具种类和别的机器去重', [{ device: 'a', events: [ev('claude', '1', 100)] }, { device: 'b', builtIn: { ...native, [wsl]: 'claude' }, events: [ev(wsl, '1', 100)] }]],
  ['同一台上，Windows 和 WSL 的同一请求也只算一次', [{ device: 'b', builtIn: { ...native, [wsl]: 'claude' }, events: [ev(wsl, '1', 100), ev('claude', '1', 100)] }]],
]
files['usage-merge.json'] = usageCases.map(([name, list, scope = {}]) => ({ name, list: list.map(d => ({ builtIn: native, ...d })), scope })).map(({ name, list: devices, scope }) => ({ name, devices, scope, merged: mergeUsage(devices, scope) }))

const T = 1800000000000, m = minute, R = T + 3 * 86400_000
const row = (device, first, last, value, more = {}) => ({ device, ref: '1', series: 'weekly', first: T + first * m, last: T + last * m, value, resetsAt: R, duration: week, ...more })
const money = (device, first, last, value, series = 'balance:CNY:total') => row(device, first, last, value, { series, resetsAt: null, duration: null })
const total = (device, first, last, value) => money(device, first, last, value), part = (device, first, last, kind, value) => money(device, first, last, value, `balance:CNY:${kind}`)
const at = (device, ...points) => points.map(([t, value]) => row(device, t, t, value)), cash = r => ({ ...r, series: 'balance:CNY:total', resetsAt: null, duration: null }), day = 24 * hour
const sampleCases = [
  ['只有一个来源：原样', [row('a', 0, 10, 40), row('a', 12, 20, 41), row('a', 100, 120, 50)]],
  ['两台看法一致：不断开', [row('a', 0, 240, 40), row('b', 100, 140, 40)]],
  ['两台都一直在看：只用一台的', [row('a', 0, 10, 40), row('a', 12, 30, 44), row('b', 0, 13, 40), row('b', 15, 30, 44)]],
  ['顺序排反：余额不能多出充值', [total('a', 0, 5, 9.5), total('a', 6, 20, 9.1), total('b', 0, 7, 9.5), total('b', 9, 20, 9.1)]],
  ['顺序排反：额度不能多出重置卡', [row('a', 0, 5, 40), row('a', 6, 6, 70), row('b', 0, 6.1, 40), row('b', 8, 30, 70)]],
  ['停下以后，另一台还有一次旧读数', [row('a', 0, 16, 40), row('a', 17, 20, 70), row('b', 20.2, 20.2, 40), row('b', 22, 40, 70)]],
  ['真的充值：两台都看到，只算一次', [total('a', 0, 10, 9), total('a', 12, 40, 59), total('b', 0, 14, 9), total('b', 16, 40, 59)]],
  ['真的用了重置卡，另一台已经关机', [row('a', 0, 10, 70), row('b', 0, 12, 70), row('b', 14, 60, 3)]],
  ['新的一周：以新周期为准，旧读数不能把它拉回去', [row('a', 0, 10, 95), row('a', 12, 30, 2, { resetsAt: R + 7 * 86400_000 }), row('b', 0, 13, 95), row('b', 15, 30, 2, { resetsAt: R + 7 * 86400_000 })]],
  ['轮流开机：连起来', [row('a', 0, 60, 40), row('b', 50, 200, 40), row('b', 202, 300, 46), row('a', 290, 400, 46)]],
  ['真的用了重置卡，有一台刷新慢：不能先掉到它的旧值', [row('a', 0, 8, 52), row('a', 10, 40, 1), row('b', 0, 9, 52), row('b', 11, 40, 1), row('c', 0, 0, 36), row('c', 15, 40, 1)]],
  ['都关机：断开', [row('a', 0, 10, 40), row('b', 100, 110, 55)]],
  ['余额分项各自变化：整组一起看，不能只加上一部分', [part('a', 0, 10, 'topped_up', 9), part('a', 0, 10, 'granted', 5), part('b', 5, 20, 'topped_up', 9), part('b', 5, 11, 'granted', 5), part('b', 13, 20, 'granted', 4)]],
  ['一台给分项，一台给总额', [part('a', 0, 10, 'topped_up', 9), part('a', 0, 10, 'granted', 5), total('b', 5, 20, 14), total('b', 22, 40, 13)]],
  ['几个窗口互不影响', [row('a', 0, 60, 20, { series: 'grokbot-weekly' }), row('b', 10, 30, 5, { series: 'monthly' }), row('b', 10, 30, 20, { series: 'grokbot-weekly' })]],
  ['同一台机器上的两个来源', [row('a', 0, 10, 40, { ref: '2' }), row('a', 8, 50, 41, { ref: '1' })]],
  ['先有小幅回落，再真的重置：两次分开，不能拿前一次当后一次的证据', [...at('a', [0, 50], [2, 49], [4, 70], [6, 2]), ...at('b', [0, 50], [2, 49], [9, 2])]],
  ['两台都完整看到充值和花费，时钟差一分钟：一笔都不能少', [...at('a', [0, 10], [2, 60], [3, 50]).map(cash), ...at('b', [0.1, 10], [3.1, 60], [4.1, 50]).map(cash)]],
  ['接班的机器第一次读到的就是重置以后的：立刻生效', [row('a', 0, 0, 70), row('b', 1, 1, 3)]],
  ['只有一台说降过又升回来，另一台一直没变：不算', [...at('a', [0, 70], [2, 50], [4, 70]), row('b', 0, 20, 70)]],
  ['旧读数没有重置时间：不能压过新的一周', [row('c', -3, -3, 89, { resetsAt: null }), row('a', -2, 0, 90), row('b', 1, 1, 2, { resetsAt: R + 7 * day })]],
  ['重置时间每次都漂几小时：还是同一周', [row('a', 0, 0, 40), row('b', 60, 60, 41, { resetsAt: R + 4 * hour }), row('b', 120, 120, 42, { resetsAt: R + 8 * hour })]],
  ['重置前的读数排反：只有一次重置卡', [...at('a', [0, 67], [2, 90], [4, 1]), ...at('b', [0.1, 67], [2.1, 75], [4.1, 1])]],
  ['一台看到充值后关机，另一台接着看到下一次充值', [total('a', 0, 0, 10), total('a', 12, 12, 60), total('b', 18, 18, 50), total('b', 22, 40, 90)]],
  ['合盖回来的机器仍是旧读数：不能抹掉别人看到的充值', [...at('a', [0, 10], [2, 60], [12, 30], [24, 15], [26, 10]).map(cash), total('b', 0.5, 26.5, 10)]],
  ['一台给总额、一台给分项：接手后按分项', [total('a', 0, 0, 15), part('b', 1, 1, 'topped_up', 10), part('b', 1, 1, 'granted', 5), part('b', 3, 3, 'topped_up', 60), part('b', 3, 3, 'granted', 4)]],
  ['交接时另一台的时钟慢：旧读数不用', [...at('a', [0, 40], [2, 44], [4, 48]), ...at('b', [3, 40], [5, 44], [7, 48], [20, 49])]],
  ['余额分项：旧读数整组跳过，不能只丢掉其中一项', [part('a', 0, 10, 'topped_up', 9), part('a', 0, 8, 'granted', 5), part('a', 10, 10, 'granted', 4), part('b', 5, 20, 'topped_up', 9), part('b', 5, 11, 'granted', 5), part('b', 13, 20, 'granted', 4)]],
  ['余额分项：交接落在两次读数之间，等下一次读数', [part('a', 0, 12, 'topped_up', 9), part('a', 0, 12, 'granted', 4), part('b', 5, 20, 'topped_up', 9), part('b', 5, 11, 'granted', 5), part('b', 13, 20, 'granted', 4)]],
  ['中间一台只有旧读数：不能拿它当下一台的依据', [row('a', 0, 8, 40), row('a', 10, 10, 70), row('b', 10.2, 10.2, 40), row('c', 10.3, 10.3, 40), row('c', 12, 12, 70)]],
  ['连续两次交接：中间一台报的是对的，也不能忘了更早用过的', [row('a', 0, 8, 40), row('a', 10, 10, 70), row('b', 10.1, 10.1, 70), row('c', 10.2, 10.2, 40), row('c', 12, 12, 70)]],
  ['余额分项：回看的起点落在两次读数之间，不能拼出半份余额', [part('a', 0, 10, 'topped_up', 9), part('a', 0, 4, 'granted', 6), part('a', 8, 10, 'granted', 5), part('b', 11, 11, 'topped_up', 9), part('b', 11, 11, 'granted', 4)]],
  ['现在落在两次读数之间：只显示到上一次读数', [part('a', 0, 12, 'topped_up', 9), part('a', 0, 8, 'granted', 5), part('a', 12, 12, 'granted', 4)], T + 10 * m],
  ['现在落在一段读数中间：显示到现在', [row('a', 0, 5, 40), row('a', 7, 20, 41)], T + 10 * m],
  ['交接后一直是旧读数：是真的，要用', [...at('a', [0, 40], [2, 70]), row('b', 1, 30, 40)]],
]
for (const [name, rows, now] of sampleCases) if (JSON.stringify(mergeSamples(rows, now)) !== JSON.stringify(mergeSamples([...rows].reverse(), now))) throw new Error(`结果和输入次序有关：${name}`)
files['samples-merge.json'] = sampleCases.map(([name, rows, now]) => ({ name, rows, now: now ?? null, merged: mergeSamples(rows, now) }))

const cyc = (device, id, resetsAt, first, last, total, more = {}) => ({
  device, ref: '1', id, window: 'weekly', duration: week, resetsAt, first: T + first * hour, last: T + last * hour, total, peak: total, resets: 0, samples: 10, closed: false, ...more,
})
const five = { window: '5h', duration: 18000 }, W = T + 7 * day
const pt = (device, resetsAt, first, value, last = first) => row(device, first * 60, last * 60, value, { resetsAt })
const cycleCases = [
  ['只有一个来源', [cyc('a', 1, W, 0, 160, 40, { closed: true }), cyc('a', 2, W + 7 * day, 170, 200, 5)]],
  ['同一周期取大的，不相加', [cyc('a', 1, W, 0, 20, 40), cyc('b', 9, W + 30_000, 5, 90, 62)]],
  ['有完整变化点：累计、最高、重置卡都由合并后的曲线算出', [cyc('a', 1, W, 0, 50, 90), cyc('b', 4, W, 60, 100, 40)], [pt('a', W, 0, 20), pt('a', W, 50, 90), pt('b', W, 60, 40)]],
  ['一台误记的重置卡，曲线没有用它：周期里也没有', [cyc('a', 1, W, 0, 4, 140, { peak: 70, resets: 1 }), cyc('b', 1, W, 0, 20, 70)], [pt('a', W, 0, 70), pt('a', W, 0.05, 50), pt('a', W, 0.1, 70), pt('b', W, 0, 70, 20)]],
  ['升级前的周期没有完整变化点：和单机记录取大的', [cyc('a', 1, W, 0, 50, 90, { resets: 1, peak: 60 })], [pt('a', W, 40, 30), pt('a', W, 50, 50)]],
  ['重置时间漂移：每次相差不多，还是同一周', [cyc('a', 1, W, 0, 0, 40), cyc('b', 1, W + 8 * hour, 1, 2, 42)], [pt('a', W, 0, 40), pt('b', W + 4 * hour, 1, 41), pt('b', W + 8 * hour, 2, 42)]],
  ['没有重置时间、有变化点：周期按曲线', [cyc('a', 1, null, 0, 2, 10), cyc('b', 1, null, 1, 3, 60)], [pt('a', null, 0, 10, 2), pt('b', null, 1, 60, 3)]],
  ['一台关机没看到新周期，仍要算已结束', [cyc('a', 1, W, 0, 20, 40), cyc('b', 1, W, 0, 160, 70, { closed: true }), cyc('b', 2, W + 7 * day, 170, 180, 3)]],
  ['都没看到结尾：尾部缺失', [cyc('a', 1, W, 0, 20, 40, { closed: true }), cyc('a', 2, W + 7 * day, 170, 180, 3), cyc('b', 1, W, 0, 90, 60)]],
  ['月窗口没有时长：也要判断尾部缺失', [cyc('a', 1, W, 0, 100, 50, { window: 'monthly', duration: null, closed: true })]],
  ['5 小时窗口相差超过 20 分钟是两轮，token 时间段不重叠', [cyc('a', 1, T + 5 * hour, 0, 2, 30, five), cyc('b', 1, T + 5 * hour + 21 * m, 1, 3, 30, five)]],
  ['两个窗口重置时间相同：分开算', [cyc('a', 1, T + 5 * hour, 0, 2, 30, { window: 'gemini-5h', duration: 18000 }), cyc('a', 2, T + 5 * hour, 0, 2, 10, { window: '3p-5h', duration: 18000 })]],
  ['同一台机器上的两个来源', [cyc('a', 1, W, 0, 20, 40), cyc('a', 2, W, 0, 30, 44, { ref: '2' })]],
  ['没有重置时间的：落在已有周期里就算进去，其余时间重叠的合成一期', [cyc('a', 1, null, 10, 20, 40, { duration: null }), cyc('b', 1, W, 40, 60, 45), cyc('a', 2, null, 400, 420, 8, { duration: null }), cyc('b', 2, null, 410, 430, 9, { duration: null })]],
  ['没有重置时间的：别的机器独有的后一轮不能丢', [cyc('a', 1, null, 1, 2, 30, five), cyc('b', 1, T + 5 * hour, 0, 5, 40, five), cyc('b', 2, null, 6, 7, 25, five)]],
  ['旧读数没有重置时间：不能算进后来的一周', [cyc('a', 1, null, 0, 0, 80), cyc('b', 1, T + 216 * hour, 50, 50, 5)], [pt('a', null, 0, 80), pt('b', T + 216 * hour, 50, 5)]],
  ['没有重置时间，但落在已知的一轮里：用量不能丢', [cyc('a', 1, T + 5 * hour, 0, 1, 20, five), cyc('b', 1, null, 3, 4, 100, five)]],
  ['没有重置时间，从上一轮结束时开始：是另一轮', [cyc('a', 1, T + 5 * hour, 0, 1, 20, five), cyc('b', 1, null, 5, 6, 30, five)]],
  ['窗口从每周变成 5 小时：短周期的记录不能被以前的变化点挡掉', [cyc('a', 1, W, 0, 50, 40, { window: 'primary' }), cyc('a', 2, T + 65 * hour, 60, 62, 30, { window: 'primary', duration: 18000 })], [{ ...pt('a', W, 0, 40, 50), series: 'primary' }]],
  ['窗口从每周变成 5 小时：两种各算各的，跨过旧周重置点的一轮不少算', [cyc('a', 1, W, 0, 50, 40, { window: 'primary' }), cyc('a', 2, T + 169 * hour, 164, 166, 30, { window: 'primary', duration: 18000 })]],
  ['重置时间相同、时长不同：和输入次序无关', [cyc('a', 1, T + 5 * hour, 0, 1, 20, { ...five, closed: true }), cyc('a', 2, T + 10 * hour, 5, 6, 30, five), cyc('b', 1, T + 10 * hour, 6, 7, 35, { window: '5h', duration: week })]],
]
for (const [name, rows, samples = []] of cycleCases) if (JSON.stringify(mergeCycles(rows, samples)) !== JSON.stringify(mergeCycles([...rows].reverse(), [...samples].reverse()))) throw new Error(`结果和输入次序有关：${name}`)
files['cycles-merge.json'] = cycleCases.map(([name, rows, samples = []]) => ({ name, rows, samples, merged: mergeCycles(rows, samples) }))

const src = (device, ref, account, at, title = null, links = [], resetsAt = null) => ({ device, ref, provider: 'claude', account, at, resetsAt, title, links })
const accountCases = [
  ['同一账号合成一张，取较新的结果', 'b', [src('a', '1', 'x', 200, '甲', ['claude']), src('b', '2', 'x', 100, null, ['claude'])]],
  ['本机起的名字优先', 'b', [src('a', '1', 'x', 200, '甲'), src('b', '2', 'x', 100, '乙')]],
  ['同时取得时本机优先', 'b', [src('a', '1', 'x', 100), src('b', '2', 'x', 100)]],
  ['同一台机器上的两个来源也合并', 'a', [src('a', '1', 'x', 100, null, ['claude']), src('a', '2', 'x', 300, null, ['0123456789abcdef'])]],
  ['重置卡取最近读到的，不跟着额度走', 'b', [src('a', '1', 'x', 200, null, [], 150), src('b', '2', 'x', 300, null, [], 100)]],
  ['认不出账号的不合并', 'a', [src('a', '1', null, 100), src('b', '1', null, 200), src('b', '2', 'y', null)]],
]
files['accounts-merge.json'] = accountCases.map(([name, local, sources]) => ({ name, local, sources, cards: mergeAccounts(local, sources) }))

// 窗口的期限：到了哪个时刻就不能再当成现在的余量。都在 70 秒前读到，那次成功。
// until：不能用的原因，expired 是到期作废，reset 是过了重置时间，unknown 是该有到期时间却没有，unmeasured 是没有有效的总量、百分比只是占位。
const expiring = (provider, w) => provider === 'stepfun' || provider === 'qoder' && w.id === 'plan', NOW = 1800000000000
const windowState = (provider, w) => {
  const past = t => t != null && t <= NOW
  if (past(w.expiresAt)) return { state: 'awaiting', until: 'expired' }
  if (past(w.resetsAt)) return { state: 'awaiting', until: 'reset' }
  if (w.measured === false || provider === 'mimo' && w.measured == null && w.used >= 100) return { state: 'awaiting', until: 'unmeasured' }
  if (expiring(provider, w) && w.expiresAt == null && w.resetsAt === null) return { state: 'lastKnown', until: 'unknown' }
  return { state: 'current', until: null }
}
const windowValid = w => w.expiresAt == null || Number.isInteger(w.expiresAt) && w.expiresAt >= 0 && w.expiresAt <= 4102444800000
const win = (more = {}) => ({ id: 'plan', label: { key: 'window.plan', params: {} }, used: 97, resetsAt: null, duration: null, ...more })
const weekly = (more = {}) => ({ id: 'weekly', label: { key: 'window.weekly', params: {} }, used: 97, resetsAt: NOW + 86400_000, duration: week, ...more })
files['window-expiry.json'] = { now: NOW, readAt: NOW - 70_000, cases: [
  ['一次性额度，还有 1 毫秒到期', 'stepfun', win({ expiresAt: NOW + 1 })],
  ['正好到期', 'stepfun', win({ expiresAt: NOW })],
  ['已经到期', 'stepfun', win({ expiresAt: NOW - 1000 })],
  ['旧版没有传到期时间', 'stepfun', win()],
  ['到期时间写成 null，和没有传一样', 'stepfun', win({ expiresAt: null })],
  ['一次性额度的厂商，但这个窗口会重置', 'stepfun', win({ resetsAt: NOW + 1000 })],
  ['套餐有效期内', 'qoder', win({ expiresAt: NOW + 1 })],
  ['套餐已经到期', 'qoder', win({ expiresAt: NOW })],
  ['套餐没有给到期时间', 'qoder', win()],
  ['同一家的团队额度本来就没有期限', 'qoder', win({ id: 'organization' })],
  ['真的用完了', 'mimo', win({ used: 100, resetsAt: NOW + 1000, measured: true })],
  ['没有有效的总量，100 是占位', 'mimo', win({ used: 100, resetsAt: NOW + 1000, measured: false })],
  ['旧版没有写是不是占位', 'mimo', win({ used: 100, resetsAt: NOW + 1000 })],
  ['旧版没有写，但还有剩余，不会是占位', 'mimo', win({ used: 97, resetsAt: NOW + 1000 })],
  ['普通周期', 'codex', weekly()],
  ['普通周期，正好到重置时间', 'codex', weekly({ resetsAt: NOW })],
  ['普通窗口没有重置时间', 'codex', weekly({ resetsAt: null })],
  ['重置在前、到期在后：过了重置时间', 'stepfun', win({ resetsAt: NOW - 1, expiresAt: NOW + 1000 })],
  ['到期在前、重置在后：已经作废，等不到重置', 'stepfun', win({ resetsAt: NOW + 1000, expiresAt: NOW - 1 })],
  ['负数不收', 'stepfun', win({ expiresAt: -1 })],
  ['超过 2100 年不收', 'stepfun', win({ expiresAt: 4102444800001 })],
  ['文字不收', 'stepfun', win({ expiresAt: '2027-01-15' })],
].map(([name, provider, window]) => ({ name, provider, window, valid: windowValid(window), ...(windowValid(window) ? windowState(provider, window) : { state: null, until: null }) })) }

let bad = 0
for (const [name, value] of Object.entries(files)) {
  const file = path.join(here, name), text = JSON.stringify(value, null, 1) + '\n'
  if (!process.argv.includes('--check')) fs.writeFileSync(file, text)
  else if (JSON.stringify(JSON.parse(fs.readFileSync(file, 'utf8'))) !== JSON.stringify(value)) { console.error(`${name} 和参考实现不一致`); bad++ }
}
console.log(process.argv.includes('--check') ? (bad ? '' : '样本一致') : `写了 ${Object.keys(files).length} 个文件`)
process.exit(bad ? 1 : 0)
