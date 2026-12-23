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

// MARK: 三、同步码和加密通道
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

// MARK: 八、合并规则
const tokens = e => e.input + e.output + e.cacheRead + e.write5m + e.write1h
const builtIn = ['claude', 'codex', 'agy']

// scope：{ device } 看某一台，{ links: ['设备 来源'] } 看某张卡，都没有就是全部；until 只算这之前的请求。
function mergeUsage(devices, { device: only, links, until = Infinity } = {}) {
  const kept = new Map()
  for (const { device, disabled = [], events } of devices) {
    if (only && device !== only) continue
    for (const e of events) {
      if (disabled.includes(e.source) || links && !links.includes(`${device} ${e.source}`)) continue
      const key = JSON.stringify(builtIn.includes(e.source) ? [e.source, e.id] : [e.source, e.id, device])
      const old = kept.get(key)
      if (!old || tokens(e) > tokens(old.e) || tokens(e) === tokens(old.e) && device < old.device) kept.set(key, { device, e })
    }
  }
  const share = {}
  let requests = 0
  for (const { device, e } of kept.values()) if (e.ts < until) { requests++; share[device] = (share[device] ?? 0) + tokens(e) }
  return { requests, tokens: Object.values(share).reduce((a, b) => a + b, 0), share: Object.fromEntries(Object.entries(share).sort()) }
}

const member = r => `${r.device} ${r.ref}`
const hour = 3600_000, hold = 16 * 60_000
const tolerance = d => !(d > 0) ? 6 * hour : d <= 12 * 3600 ? hour / 3 : d <= 36 * 3600 ? 2 * hour : 6 * hour
const groupOf = r => r.series.startsWith('balance:') ? r.series.split(':').slice(0, 2).join(':') : r.series
const strip = ({ device, ref, ...r }) => r

function mergeSamples(rows) {
  const out = []
  for (const group of [...new Set(rows.map(groupOf))]) out.push(...mergeGroup(rows.filter(r => groupOf(r) === group)))
  return out.sort(by(r => r.series, r => r.first))
}
function mergeGroup(rows) {
  const who = [...new Set(rows.map(member))].sort()
  if (who.length < 2) return rows.map(strip)
  // 每个来源的“看法”：从一次变化到下一次变化；停了以后再保留 16 分钟。余额的一个看法包含当时的全部系列。
  const views = who.flatMap(w => {
    const mine = rows.filter(r => member(r) === w), starts = [...new Set(mine.map(r => r.first))].sort((a, b) => a - b)
    return starts.map((from, i) => {
      const live = mine.filter(r => r.first <= from && r.last >= from), next = starts[i + 1] ?? Infinity
      const seen = Math.min(Math.max(...live.map(r => r.last)), next - 1)
      return { w, from, seen, until: Math.min(next, seen + hold), live, total: live.reduce((n, r) => n + r.value, 0), balance: live[0].series.startsWith('balance:') }
    })
  })
  // 小于 0 表示 a 用得更多：先比是不是更新的周期，再比数值。0 表示一样。
  const compare = (a, b) => {
    const [x, y] = [a.live[0], b.live[0]]
    if (!a.balance && x.resetsAt !== null && y.resetsAt !== null && Math.abs(x.resetsAt - y.resetsAt) > tolerance(x.duration ?? y.duration)) return y.resetsAt - x.resetsAt
    return a.balance ? a.total - b.total : b.total - a.total
  }
  // 每个来源自己看到的回退（充值、用了重置卡）发生在什么时候。
  const drops = views.filter((v, i) => i && views[i - 1].w === v.w && v.from - views[i - 1].seen <= hold && compare(v, views[i - 1]) > 0)
  const edges = [...new Set(views.flatMap(v => [v.from, v.until, v.from + hold, v.until + hold]))].sort((a, b) => a - b), out = []
  let open = [], shown, waiting
  for (const [i, from] of edges.entries()) {
    const valid = views.filter(v => v.from <= from && v.until > from)
    if (!valid.length) { open = []; shown = waiting = undefined; continue }
    let best = valid.reduce((a, b) => (compare(a, b) || (a.w < b.w ? -1 : 1)) < 0 ? a : b)
    if (shown && compare(best, shown) > 0) {
      waiting ??= from
      const confirmed = valid.every(v => drops.some(d => d.w === v.w && d.from <= from && d.from > from - hold))
      if (!confirmed && from < waiting + hold) best = shown; else waiting = undefined
    } else waiting = undefined
    const to = (edges[i + 1] ?? Infinity) - 1, seen = Math.min(to, Math.max(...valid.map(v => v.seen))), last = Math.max(from, seen)
    // 没人再看到新的读数，只是保留期到了：内容一样就不输出。
    const same = open.length === best.live.length && best.live.every(r => open.some(o => o.series === r.series && o.value === r.value))
    if (best === shown || seen < from && same) { for (const r of open) r.last = Math.max(r.last, seen) } else {
      open = best.live.map(r => ({ ...strip(r), first: from, last })); out.push(...open)
    }
    shown = best
  }
  return out
}

const isShort = c => c.duration > 0 && c.duration <= 86400 || c.window === '5h' || c.window.endsWith('-5h')
// replayed：由合并后的变化点重放得到的每期累计，[{ window, resetsAt, total }]，没有就不传。
function mergeCycles(rows, replayed = []) {
  return [...new Set(rows.map(r => r.window))].sort().flatMap(window => {
    const all = rows.filter(r => r.window === window), known = all.filter(c => c.resetsAt !== null).sort(by(c => c.resetsAt, member, c => c.id))
    const groups = []
    for (const c of known) {
      const g = groups.at(-1)
      if (g && c.resetsAt - g[0].resetsAt <= tolerance(g[0].duration ?? c.duration)) g.push(c); else groups.push([c])
    }
    const spans = groups.map(g => { const duration = g.find(c => c.duration > 0)?.duration ?? null, end = g[0].resetsAt; return { g, end, duration, start: duration ? end - duration * 1000 : Math.min(...g.map(c => c.first)) } })
    // 没有重置时间的记录对不上，只用一个来源的，而且不能落在已有的周期里。
    const loose = all.filter(c => c.resetsAt === null), one = loose.map(member).sort()[0]
    for (const c of loose.filter(c => member(c) === one && spans.every(s => c.last < s.start || c.first > s.end))) spans.push({ g: [c], start: c.first, end: c.last, duration: c.duration, loose: true })
    spans.sort(by(s => s.end, s => s.start))
    let reached = -Infinity
    return spans.map(({ g, start, end, duration, loose }, i) => {
      const max = k => Math.max(...g.map(c => c[k])), last = max('last'), resetsAt = loose ? null : end
      const total = Math.max(max('total'), ...replayed.filter(r => r.window === window && resetsAt !== null && Math.abs(r.resetsAt - resetsAt) <= tolerance(duration)).map(r => r.total))
      const closed = i < spans.length - 1 || g.some(c => c.closed), from = Math.max(start, reached)
      reached = Math.max(reached, end)
      return { window, resetsAt, duration, first: Math.min(...g.map(c => c.first)), last, total, peak: max('peak'), resets: max('resets'), samples: g.reduce((n, c) => n + c.samples, 0),
        closed, incomplete: closed && !isShort({ window, duration }) && total < 99 && resetsAt !== null && resetsAt - last > 36 * hour, tokens: [from, Math.max(from, end)] }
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
    ['glm', 'china', 'example.key'], ['glm', 'international', 'example.key'], ['deepseek', '', 'sk-example'],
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
]
files['usage-merge.json'] = usageCases.map(([name, devices, scope = {}]) => ({ name, devices, scope, merged: mergeUsage(devices, scope) }))

const T = 1800000000000, m = 60_000, week = 604800, R = T + 3 * 86400_000
const row = (device, first, last, value, more = {}) => ({ device, ref: '1', series: 'weekly', first: T + first * m, last: T + last * m, value, resetsAt: R, duration: week, ...more })
const money = (device, first, last, value, series = 'balance:CNY:total') => row(device, first, last, value, { series, resetsAt: null, duration: null })
const total = (device, first, last, value) => money(device, first, last, value), part = (device, first, last, kind, value) => money(device, first, last, value, `balance:CNY:${kind}`)
const sampleCases = [
  ['只有一个来源：原样', [row('a', 0, 10, 40), row('a', 12, 20, 41), row('a', 100, 120, 50)]],
  ['两台看法一致：不断开', [row('a', 0, 240, 40), row('b', 100, 140, 40)]],
  ['一台先看到上升：马上算', [row('a', 0, 10, 40), row('a', 12, 30, 44), row('b', 0, 13, 40), row('b', 15, 30, 44)]],
  ['顺序排反：余额不能多出充值', [total('a', 0, 5, 9.5), total('a', 6, 20, 9.1), total('b', 0, 7, 9.5), total('b', 9, 20, 9.1)]],
  ['顺序排反：额度不能多出重置卡', [row('a', 0, 5, 40), row('a', 6, 6, 70), row('b', 0, 6.1, 40), row('b', 8, 30, 70)]],
  ['停下以后，另一台还有一次旧读数', [row('a', 0, 5, 40), row('a', 6, 20, 70), row('b', 20.2, 20.2, 40), row('b', 22, 40, 70)]],
  ['真的充值：两台都看到才算', [total('a', 0, 10, 9), total('a', 12, 40, 59), total('b', 0, 14, 9), total('b', 16, 40, 59)]],
  ['真的用了重置卡，另一台已经关机：保留 16 分钟后生效', [row('a', 0, 10, 70), row('b', 0, 12, 70), row('b', 14, 60, 3)]],
  ['新的一周：以新周期为准，旧读数不能把它拉回去', [row('a', 0, 10, 95), row('a', 12, 30, 2, { resetsAt: R + 7 * 86400_000 }), row('b', 0, 13, 95), row('b', 15, 30, 2, { resetsAt: R + 7 * 86400_000 })]],
  ['轮流开机：连起来', [row('a', 0, 60, 40), row('b', 50, 200, 40), row('b', 202, 300, 46), row('a', 290, 400, 46)]],
  ['真的用了重置卡，有一台刷新慢：不能先掉到它的旧值', [row('a', 0, 8, 52), row('a', 10, 40, 1), row('b', 0, 9, 52), row('b', 11, 40, 1), row('c', 0, 0, 36), row('c', 15, 40, 1)]],
  ['都关机：断开', [row('a', 0, 10, 40), row('b', 100, 110, 55)]],
  ['余额分项各自变化：整组一起看，不能只加上一部分', [part('a', 0, 10, 'topped_up', 9), part('a', 0, 10, 'granted', 5), part('b', 5, 20, 'topped_up', 9), part('b', 5, 11, 'granted', 5), part('b', 13, 20, 'granted', 4)]],
  ['一台给分项，一台给总额', [part('a', 0, 10, 'topped_up', 9), part('a', 0, 10, 'granted', 5), total('b', 5, 20, 14), total('b', 22, 40, 13)]],
  ['几个窗口互不影响', [row('a', 0, 60, 20, { series: 'grokbot-weekly' }), row('b', 10, 30, 5, { series: 'monthly' }), row('b', 10, 30, 20, { series: 'grokbot-weekly' })]],
  ['同一台机器上的两个来源', [row('a', 0, 10, 40, { ref: '2' }), row('a', 8, 50, 41, { ref: '1' })]],
]
files['samples-merge.json'] = sampleCases.map(([name, rows]) => ({ name, rows, merged: mergeSamples(rows) }))

const cyc = (device, id, resetsAt, first, last, total, more = {}) => ({
  device, ref: '1', id, window: 'weekly', duration: week, resetsAt, first: T + first * hour, last: T + last * hour, total, peak: total, resets: 0, samples: 10, closed: false, ...more,
})
const five = { window: '5h', duration: 18000 }, day = 24 * hour, W = T + 7 * day
const cycleCases = [
  ['只有一个来源', [cyc('a', 1, W, 0, 160, 40, { closed: true }), cyc('a', 2, W + 7 * day, 170, 200, 5)]],
  ['同一周期取大的，不相加', [cyc('a', 1, W, 0, 20, 40), cyc('b', 9, W + 30_000, 5, 90, 62)]],
  ['曲线重放出来的更大：用曲线的', [cyc('a', 1, W, 0, 50, 90, { peak: 85, resets: 1 }), cyc('b', 4, W, 60, 100, 52, { peak: 50, resets: 1 })], [{ window: 'weekly', resetsAt: W, total: 137 }]],
  ['一台关机没看到新周期，仍要算已结束', [cyc('a', 1, W, 0, 20, 40), cyc('b', 1, W, 0, 160, 70, { closed: true }), cyc('b', 2, W + 7 * day, 170, 180, 3)]],
  ['都没看到结尾：尾部缺失', [cyc('a', 1, W, 0, 20, 40, { closed: true }), cyc('a', 2, W + 7 * day, 170, 180, 3), cyc('b', 1, W, 0, 90, 60)]],
  ['月窗口没有时长：也要判断尾部缺失', [cyc('a', 1, W, 0, 100, 50, { window: 'monthly', duration: null, closed: true })]],
  ['5 小时窗口相差超过 20 分钟是两轮，token 时间段不重叠', [cyc('a', 1, T + 5 * hour, 0, 2, 30, five), cyc('b', 1, T + 5 * hour + 21 * m, 1, 3, 30, five)]],
  ['两个窗口重置时间相同：分开算', [cyc('a', 1, T + 5 * hour, 0, 2, 30, { window: 'gemini-5h', duration: 18000 }), cyc('a', 2, T + 5 * hour, 0, 2, 10, { window: '3p-5h', duration: 18000 })]],
  ['同一台机器上的两个来源', [cyc('a', 1, W, 0, 20, 40), cyc('a', 2, W, 0, 30, 44, { ref: '2' })]],
  ['没有重置时间的：落在已有周期里就不要，其余只用一个来源的', [cyc('a', 1, null, 10, 20, 40, { duration: null }), cyc('b', 1, W, 40, 60, 45), cyc('a', 2, null, 400, 420, 8, { duration: null }), cyc('b', 2, null, 410, 430, 9, { duration: null })]],
]
files['cycles-merge.json'] = cycleCases.map(([name, rows, replayed = []]) => ({ name, rows, replayed, merged: mergeCycles(rows, replayed) }))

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
