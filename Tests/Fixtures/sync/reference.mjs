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
const sourceRef = (device, local) => ['claude', 'codex', 'agy'].includes(local) ? local : id('pulsebar-source-v1', device, local).slice(0, 16)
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
const week = 604800, minute = 60_000, hour = 60 * minute, hold = 16 * minute, skew = 5 * minute, gap = 30 * minute
const tolerance = d => !(d > 0) ? 6 * hour : d <= 12 * 3600 ? hour / 3 : d <= 36 * 3600 ? 2 * hour : 6 * hour
const groupOf = r => r.series.startsWith('balance:') ? r.series.split(':').slice(0, 2).join(':') : r.series
const strip = ({ device, ref, ...r }) => r

// 把重置时间串成周期：排好序后，和前一个相差不超过容差的算同一个周期。返回每个周期的 [最早, 最晚]。
function periods(rows) {
  const out = []
  for (const r of rows.filter(r => r.resetsAt !== null).sort(by(r => r.resetsAt))) {
    const p = out.at(-1)
    if (p && r.resetsAt - p[1] <= tolerance(r.duration)) p[1] = r.resetsAt; else out.push([r.resetsAt, r.resetsAt])
  }
  return out
}
function mergeSamples(rows) {
  const out = []
  for (const group of [...new Set(rows.map(groupOf))]) out.push(...mergeGroup(rows.filter(r => groupOf(r) === group)))
  return out.sort(by(r => r.series, r => r.first))
}
function mergeGroup(rows) {
  const who = [...new Set(rows.map(member))].sort()
  if (who.length < 2) return rows.map(strip)
  const cycles = periods(rows)
  const views = who.flatMap(w => {
    const mine = rows.filter(r => member(r) === w), starts = [...new Set(mine.map(r => r.first))].sort((a, b) => a - b)
    let before
    return starts.map((from, i) => {
      const live = mine.filter(r => r.first <= from && r.last >= from), r = live[0]
      const seen = Math.min(Math.max(...live.map(r => r.last)), (starts[i + 1] ?? Infinity) - 1)
      let cycle = r.resetsAt === null ? cycles.findIndex(c => c[1] > from) : cycles.findIndex(c => c[0] <= r.resetsAt && r.resetsAt <= c[1])
      if (cycle < 0) cycle = cycles.length
      const level = r.series.startsWith('balance:') ? -live.reduce((n, r) => n + r.value, 0) : r.value
      return before = { w, from, seen, live, cycle, level, before }
    })
  }).sort(by(v => v.from, v => v.w))
  const more = (a, b) => a.cycle - b.cycle || a.level - b.level
  const still = (v, old) => v.cycle === old.cycle && v.level >= old.level

  // 回退：比自己上一次少；自己没少时，比所有来源里最近一次读数少。
  const falls = []
  views.forEach((v, i) => {
    const at = p => Math.min(p.seen, v.from - 1)
    const latest = views.slice(0, i).filter(p => p.from < v.from).sort((a, b) => at(b) - at(a) || more(b, a) || (a.w < b.w ? -1 : 1))[0]
    const own = v.before && v.from - v.before.seen <= hold && more(v, v.before) < 0, from = own ? v.before : latest
    if (from && more(v, from) < 0) falls.push({ v, own, old: from, lo: at(from), hi: v.from })
  })
  // 是不是同一次：时间接得上，而且降下来以后的值更接近对方降了以后的，而不是降之前的。
  const same = (a, b) => a.lo <= b.hi + skew && a.hi >= b.lo - skew && a.v.cycle === b.v.cycle
    && Math.abs(a.v.level - b.v.level) <= Math.abs(a.v.level - b.old.level)
  // 每个来源要么自己也看到了这次回退，要么没有反证（之后一个保留期内仍读到不比原来少的值）。
  const real = falls.filter(f => who.every(w => {
    if (falls.some(g => g.own && g.v.w === w && same(f, g))) return true
    const start = f.own ? f.hi + skew : f.hi
    return !views.some(v => v.w === w && v.seen > start && v.from <= start + hold && still(v, f.old))
  })).sort(by(f => f.hi, f => f.v.w))
  const events = []
  for (const rest = [...real]; rest.length;) {
    const first = rest[0], e = { at: first.hi, old: first.old, by: new Map() }
    for (const f of [...rest]) if (!e.by.has(f.v.w) && same(f, first)) { e.by.set(f.v.w, f.v.from); rest.splice(rest.indexOf(f), 1) }
    events.push(e)
  }
  // 每个看法属于第几段。
  const part = v => events.filter(e => e.by.has(v.w) ? v.from >= e.by.get(v.w) : v.from >= e.at && !(v.from <= e.at + skew && still(v, e.old))).length

  // 有人在看的时间段；每段都要有一行，中间断开超过 30 分钟就分成两行。
  const spans = []
  for (const v of views) { const s = spans.at(-1); if (s && v.from - s[1] <= gap) s[1] = Math.max(s[1], v.seen); else spans.push([v.from, v.seen]) }
  // 同一段里只在用得更多时才换；晚到的旧读数放在下一段开始之前。
  const marks = new Map()
  for (const v of views) {
    const k = part(v), low = k ? events[k - 1].at : -Infinity, high = k < events.length ? events[k].at - 1 : Infinity
    const at = Math.min(Math.max(v.from, low), high), m = marks.get(at)
    if (!m || k > m.k || k === m.k && more(v, m.v) > 0) marks.set(at, { at, k, v })
  }
  for (const [from] of spans) if (!marks.has(from)) marks.set(from, { at: from })
  const out = []; let shown, k = 0
  for (const m of [...marks.values()].sort(by(m => m.at))) {
    const begins = spans.some(s => s[0] === m.at), next = m.v && (!shown || m.k > k || more(m.v, shown) > 0)
    if (!next && !begins) continue
    if (next) { shown = m.v; k = m.k }
    out.push({ at: m.at, v: shown })
  }
  return out.flatMap(({ at, v }, i) => {
    const end = (out[i + 1]?.at ?? Infinity) - 1, last = Math.max(at, ...views.filter(x => x.from <= end).map(x => Math.min(x.seen, end)))
    return v.live.map(r => ({ ...strip(r), first: at, last, resetsAt: r.resetsAt === null ? cycles[v.cycle]?.[1] ?? null : cycles[v.cycle][1] }))
  })
}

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
  return [...new Set(rows.map(r => r.window))].sort().flatMap(window => {
    const all = rows.filter(r => r.window === window), points = samples.filter(r => r.series === window)
    // 变化点从头盖住这条记录时，只信合并后的曲线。
    const covered = c => points.some(r => member(r) === member(c) && r.first <= c.first)
    const curve = replay(mergeSamples(points)), ends = periods([...all, ...points])
    const spans = ends.map(([low, high]) => {
      const g = all.filter(c => c.resetsAt !== null && c.resetsAt >= low && c.resetsAt <= high).sort(by(c => c.resetsAt, member, c => c.id))
      const duration = g.find(c => c.duration > 0)?.duration ?? null
      return { g, end: high, resetsAt: high, duration, start: duration ? low - duration * 1000 : Math.min(...g.map(c => c.first)), curve: curve.findLast(r => r.resetsAt !== null && r.resetsAt >= low && r.resetsAt <= high) }
    }).filter(s => s.g.length)
    // 没有重置时间的：和已知周期重叠的不要；和曲线上同一段对应的归到一起；其余时间重叠的归到一起，同一个来源的两条不归。
    const loose = curve.filter(r => r.resetsAt === null).map(r => ({ g: [], start: r.first, end: r.last, curve: r }))
    for (const c of all.filter(c => c.resetsAt === null && spans.every(s => c.last < s.start || c.first > s.end)).sort(by(c => c.first, member, c => c.id))) {
      const s = loose.findLast(s => c.first <= s.end && c.last >= s.start && (s.curve || !s.g.some(o => member(o) === member(c))))
      if (s) { s.g.push(c); s.start = Math.min(s.start, c.first); s.end = Math.max(s.end, c.last) } else loose.push({ g: [c], start: c.first, end: c.last })
    }
    for (const s of loose) if (s.g.length) spans.push({ ...s, resetsAt: null, duration: s.g.find(c => c.duration > 0)?.duration ?? null })
    spans.sort(by(s => s.end, s => s.start))
    let reached = -Infinity
    return spans.map(({ g, start, end, resetsAt, duration, curve }, i) => {
      const from = curve && g.every(covered) ? [curve] : curve ? [curve, ...g] : g, max = k => Math.max(...from.map(c => c[k]))
      const last = Math.max(...g.map(c => c.last)), total = max('total'), closed = i < spans.length - 1 || g.some(c => c.closed), begin = Math.max(start, reached)
      reached = Math.max(reached, end)
      return { window, resetsAt, duration, first: Math.min(...g.map(c => c.first)), last, total, peak: max('peak'), resets: max('resets'), samples: g.reduce((n, c) => n + c.samples, 0),
        closed, incomplete: closed && !isShort({ window, duration }) && total < 99 && resetsAt !== null && resetsAt - last > 36 * hour, tokens: [begin, Math.max(begin, end)] }
    })
  })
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
  ['一台先看到上升：马上算', [row('a', 0, 10, 40), row('a', 12, 30, 44), row('b', 0, 13, 40), row('b', 15, 30, 44)]],
  ['顺序排反：余额不能多出充值', [total('a', 0, 5, 9.5), total('a', 6, 20, 9.1), total('b', 0, 7, 9.5), total('b', 9, 20, 9.1)]],
  ['顺序排反：额度不能多出重置卡', [row('a', 0, 5, 40), row('a', 6, 6, 70), row('b', 0, 6.1, 40), row('b', 8, 30, 70)]],
  ['停下以后，另一台还有一次旧读数', [row('a', 0, 5, 40), row('a', 6, 20, 70), row('b', 20.2, 20.2, 40), row('b', 22, 40, 70)]],
  ['真的充值：两台都看到，时刻取先看到的', [total('a', 0, 10, 9), total('a', 12, 40, 59), total('b', 0, 14, 9), total('b', 16, 40, 59)]],
  ['真的用了重置卡，另一台已经关机：立刻生效', [row('a', 0, 10, 70), row('b', 0, 12, 70), row('b', 14, 60, 3)]],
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
]
files['samples-merge.json'] = sampleCases.map(([name, rows]) => ({ name, rows, merged: mergeSamples(rows) }))

const cyc = (device, id, resetsAt, first, last, total, more = {}) => ({
  device, ref: '1', id, window: 'weekly', duration: week, resetsAt, first: T + first * hour, last: T + last * hour, total, peak: total, resets: 0, samples: 10, closed: false, ...more,
})
const five = { window: '5h', duration: 18000 }, W = T + 7 * day
const pt = (device, resetsAt, first, value, last = first) => row(device, first * 60, last * 60, value, { resetsAt })
const cycleCases = [
  ['只有一个来源', [cyc('a', 1, W, 0, 160, 40, { closed: true }), cyc('a', 2, W + 7 * day, 170, 200, 5)]],
  ['同一周期取大的，不相加', [cyc('a', 1, W, 0, 20, 40), cyc('b', 9, W + 30_000, 5, 90, 62)]],
  ['有完整变化点：累计、最高、重置卡都由合并后的曲线算出', [cyc('a', 1, W, 0, 50, 90), cyc('b', 4, W, 60, 100, 40)], [pt('a', W, 0, 20), pt('a', W, 50, 90), pt('b', W, 60, 40)]],
  ['单机误记的重置卡，曲线已经排除：周期里也没有', [cyc('a', 1, W, 0, 4, 140, { peak: 70, resets: 1 }), cyc('b', 1, W, 0, 20, 70)], [pt('a', W, 0, 70), pt('a', W, 0.05, 50), pt('a', W, 0.1, 70), pt('b', W, 0, 70, 20)]],
  ['升级前的周期没有完整变化点：和单机记录取大的', [cyc('a', 1, W, 0, 50, 90, { resets: 1, peak: 60 })], [pt('a', W, 40, 30), pt('a', W, 50, 50)]],
  ['重置时间漂移：曲线说是同一周，周期也只有一个', [cyc('a', 1, W, 0, 0, 40), cyc('b', 1, W + 8 * hour, 1, 2, 42)], [pt('a', W, 0, 40), pt('b', W + 4 * hour, 1, 41), pt('b', W + 8 * hour, 2, 42)]],
  ['没有重置时间、有变化点：周期按曲线', [cyc('a', 1, null, 0, 2, 10), cyc('b', 1, null, 1, 3, 60)], [pt('a', null, 0, 10, 2), pt('b', null, 1, 60, 3)]],
  ['一台关机没看到新周期，仍要算已结束', [cyc('a', 1, W, 0, 20, 40), cyc('b', 1, W, 0, 160, 70, { closed: true }), cyc('b', 2, W + 7 * day, 170, 180, 3)]],
  ['都没看到结尾：尾部缺失', [cyc('a', 1, W, 0, 20, 40, { closed: true }), cyc('a', 2, W + 7 * day, 170, 180, 3), cyc('b', 1, W, 0, 90, 60)]],
  ['月窗口没有时长：也要判断尾部缺失', [cyc('a', 1, W, 0, 100, 50, { window: 'monthly', duration: null, closed: true })]],
  ['5 小时窗口相差超过 20 分钟是两轮，token 时间段不重叠', [cyc('a', 1, T + 5 * hour, 0, 2, 30, five), cyc('b', 1, T + 5 * hour + 21 * m, 1, 3, 30, five)]],
  ['两个窗口重置时间相同：分开算', [cyc('a', 1, T + 5 * hour, 0, 2, 30, { window: 'gemini-5h', duration: 18000 }), cyc('a', 2, T + 5 * hour, 0, 2, 10, { window: '3p-5h', duration: 18000 })]],
  ['同一台机器上的两个来源', [cyc('a', 1, W, 0, 20, 40), cyc('a', 2, W, 0, 30, 44, { ref: '2' })]],
  ['没有重置时间的：落在已有周期里就不要，其余时间重叠的合成一期', [cyc('a', 1, null, 10, 20, 40, { duration: null }), cyc('b', 1, W, 40, 60, 45), cyc('a', 2, null, 400, 420, 8, { duration: null }), cyc('b', 2, null, 410, 430, 9, { duration: null })]],
  ['没有重置时间的：别的机器独有的后一轮不能丢', [cyc('a', 1, null, 1, 2, 30, five), cyc('b', 1, T + 5 * hour, 0, 5, 40, five), cyc('b', 2, null, 6, 7, 25, five)]],
]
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

let bad = 0
for (const [name, value] of Object.entries(files)) {
  const file = path.join(here, name), text = JSON.stringify(value, null, 1) + '\n'
  if (!process.argv.includes('--check')) fs.writeFileSync(file, text)
  else if (JSON.stringify(JSON.parse(fs.readFileSync(file, 'utf8'))) !== JSON.stringify(value)) { console.error(`${name} 和参考实现不一致`); bad++ }
}
console.log(process.argv.includes('--check') ? (bad ? '' : '样本一致') : `写了 ${Object.keys(files).length} 个文件`)
process.exit(bad ? 1 : 0)
