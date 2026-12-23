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

// MARK: 三、四、加密通道和配对
const pair = seed => { const e = crypto.createECDH('prime256v1'); e.setPrivateKey(sha(seed)); return e }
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

const offlineGap = 30 * 60_000, handover = 2 * 60_000
const member = r => `${r.device} ${r.ref}`
const groupOf = r => r.series.startsWith('balance:') ? r.series.split(':').slice(0, 2).join(':') : r.series
function mergeSamples(rows) {
  const out = []
  for (const group of [...new Set(rows.map(groupOf))]) out.push(...mergeGroup(rows.filter(r => groupOf(r) === group)))
  return out.sort(by(r => r.series, r => r.first))
}
function mergeGroup(rows) {
  const spans = []
  for (const who of [...new Set(rows.map(member))].sort()) {
    let span
    for (const r of rows.filter(r => member(r) === who).sort(by(r => r.first, r => r.series))) {
      if (!span || r.first - span.end > offlineGap) spans.push(span = { who, start: r.first, end: r.last, rows: [] })
      span.end = Math.max(span.end, r.last)
      span.rows.push(r)
    }
  }
  const out = []
  const use = (span, from) => { for (const { device, ref, ...r } of span.rows) if (r.last >= from) out.push({ ...r, first: Math.max(r.first, from) }) }
  const extend = (end, to) => { for (const r of out) if (r.last === end) r.last = to }
  let end = -Infinity
  while (true) {
    const next = spans.filter(s => s.start <= end && s.end > end).sort(by(s => -s.end, s => s.who))[0]
    if (next) {
      let at = end + handover
      if (next.end < at) { extend(end, next.end); end = next.end; continue }
      if (!next.rows.some(r => r.first <= at && r.last >= at)) at = Math.min(...next.rows.map(r => r.first).filter(first => first > at))
      extend(end, at - 1); use(next, at); end = next.end
    } else {
      const later = spans.filter(s => s.start > end).sort(by(s => s.start, s => s.who))[0]
      if (!later) return out
      use(later, -Infinity); end = later.end
    }
  }
}

const hour = 3600_000
const tolerance = d => !(d > 0) ? 6 * hour : d <= 12 * 3600 ? hour / 3 : d <= 36 * 3600 ? 2 * hour : 6 * hour
function sameCycle(a, b) {
  const slack = tolerance(a.duration ?? b.duration)
  if (a.resetsAt !== null && b.resetsAt !== null) return Math.abs(a.resetsAt - b.resetsAt) <= slack
  const known = [a, b].find(c => c.resetsAt !== null && c.duration > 0)
  if (known) { const other = known === a ? b : a; return other.first >= known.resetsAt - known.duration * 1000 - slack && other.last <= known.resetsAt + slack }
  const overlap = Math.min(a.last, b.last) - Math.max(a.first, b.first)
  return overlap >= 0 && overlap * 2 >= Math.min(a.last - a.first, b.last - b.first)
}
function mergeCycles(rows) {
  const groups = []
  for (const c of [...rows].sort(by(c => c.resetsAt ?? c.last, member, c => c.id))) {
    const g = groups.findLast(g => g.every(x => member(x) !== member(c)) && sameCycle(g[0], c))
    if (g) g.push(c); else groups.push([c])
  }
  let previousEnd = -Infinity
  return groups.map((g, i) => {
    const lead = [...g].sort(by(c => -c.resets, c => -c.total, c => -c.last, member))[0]
    const segment = Math.max(lead.segment, ...g.filter(c => c.last > lead.last).map(c => c.lastUsed))
    const total = Math.max(lead.base + segment, ...g.map(c => c.total)), last = Math.max(...g.map(c => c.last)), first = Math.min(...g.map(c => c.first))
    const { resetsAt, duration, resets } = lead, closed = i < groups.length - 1 || g.some(c => c.closed)
    const start = resetsAt !== null && duration > 0 ? resetsAt - duration * 1000 : first, end = resetsAt ?? last
    const from = Math.max(start, previousEnd)
    previousEnd = end
    return {
      identity: [lead.device, lead.ref, lead.id], resetsAt, duration, first, last, total, peak: Math.max(...g.map(c => c.peak)), resets, samples: g.reduce((n, c) => n + c.samples, 0),
      closed, incomplete: closed && !(duration > 0 && duration <= 86400) && total < 99 && resetsAt !== null && resetsAt - last > 36 * hour, tokens: [from, Math.max(from, end)],
    }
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

const group = sha('fixture group key'), c = pair('fixture client'), s = pair('fixture server')
const C = c.getPublicKey(), S = s.getPublicKey(), shared = c.computeSecret(S)
const [up, down] = hkdf(shared, group, Buffer.concat([Buffer.from('pulsebar-sync-v1'), C, S]))
const messages = [
  { from: 'client', counter: 0, json: { hello: { v: 1, id: device, name: 'MacBook', os: 'macos', app: '0.1.0', now: 1800000000000 } } },
  { from: 'server', counter: 0, json: { hello: { v: 1, id: 'f'.repeat(32), name: '台式机', os: 'windows', app: '0.1.0', now: 1800000000123 } } },
  { from: 'client', counter: 1, json: { pull: { state: null, usage: { store: null, after: 0 }, history: { store: null, after: 0 } } } },
]
files['channel.json'] = {
  note: '压缩结果可以和样本不同；要求能解开这些帧，并且自己加密的帧能用同一套密钥解开。',
  groupKey: hex(group), groupTag: groupTag(group), clientPrivate: hex(c.getPrivateKey()), clientPublic: hex(C), serverPrivate: hex(s.getPrivateKey()), serverPublic: hex(S),
  shared: hex(shared), clientKey: hex(up), serverKey: hex(down),
  frames: messages.map(m => ({ ...m, bytes: hex(frame(m.from === 'client' ? up : down, m.counter, m.json)) })),
}

const Na = sha('fixture nonce a'), Nb = sha('fixture nonce b')
const digest = sha('pulsebar-pair-code-v1', C, S, Na, Nb), codeOf = d => (d.readBigUInt64BE(0) % 1000000n).toString().padStart(6, '0')
const [pa, pb] = hkdf(shared, Buffer.concat([Na, Nb]), Buffer.concat([Buffer.from('pulsebar-pair-v1'), C, S]))
files['pairing.json'] = {
  aPrivate: hex(c.getPrivateKey()), aPublic: hex(C), bPrivate: hex(s.getPrivateKey()), bPublic: hex(S), aNonce: hex(Na), bNonce: hex(Nb),
  commit: hex(sha('pulsebar-pair-commit-v1', C, Na)), digest: hex(digest), code: codeOf(digest), aKey: hex(pa), bKey: hex(pb),
}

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
const sampleCases = [
  ['只有一个来源：原样', [row('a', 0, 10, 40), row('a', 12, 20, 41), row('a', 100, 120, 50)]],
  ['一台一直在看：另一台的读数不插进来', [row('a', 0, 240, 40), row('b', 120, 120, 40)]],
  ['一台关机，另一台当时也在看：无缝接上', [row('a', 0, 10, 40), row('a', 12, 20, 42), row('b', 5, 18, 41), row('b', 19, 60, 42), row('b', 61, 90, 45)]],
  ['一台关机，很久以后另一台才开：中间断开', [row('a', 0, 10, 40), row('b', 100, 110, 55)]],
  ['时钟差几秒：余额不能降了又升', [money('a', 0, 5, 9.5), money('a', 6, 20, 9.1), money('b', 0, 3, 9.5), money('b', 4, 19, 9.1)]],
  ['大幅变化时读数先后颠倒：不能当成用了重置卡', [row('a', 0, 5, 40), row('a', 7, 30, 70), row('b', 0, 4, 40), row('b', 6, 29, 70)]],
  ['关机又开机：回来以后继续由正在看的那台负责', [row('a', 0, 10, 40), row('a', 100, 200, 48), row('b', 5, 150, 40)]],
  ['同时开始：取来源小的', [row('b', 0, 5, 43), row('a', 0, 5, 42)]],
  ['同一台机器上的两个来源', [row('a', 0, 10, 40, { ref: '2' }), row('a', 8, 50, 41, { ref: '1' })]],
  ['分项换成总额：不能同时有效', [money('a', 0, 10, 5, 'balance:CNY:granted'), money('a', 0, 10, 9, 'balance:CNY:topped_up'), money('b', 5, 20, 14), money('b', 22, 40, 13)]],
  ['停下以后，另一台还有几秒旧读数：不能当成下降', [row('a', 0, 5, 40), row('a', 6, 20, 70), row('b', 3, 20.1, 40), row('b', 22, 40, 70), row('b', 42, 50, 71)]],
  ['各窗口分别接手：只有另一台读到的窗口不能丢', [row('a', 0, 60, 20, { series: 'grokbot-weekly' }), row('b', 10, 30, 5, { series: 'monthly' }), row('b', 10, 30, 20, { series: 'grokbot-weekly' })]],
  ['另一台只多看了一分钟：不换手', [row('a', 0, 10, 40), row('b', 5, 11, 39), row('b', 60, 70, 45)]],
  ['换手时刻正好在两次读数之间', [row('a', 0, 10, 40), row('b', 5, 11, 40), row('b', 20, 40, 44)]],
]
files['samples-merge.json'] = sampleCases.map(([name, rows]) => ({ name, rows, merged: mergeSamples(rows) }))

const cyc = (device, id, resetsAt, first, last, total, more = {}) => ({
  device, ref: '1', id, duration: week, resetsAt, first: T + first * hour, last: T + last * hour, lastUsed: total, segment: total, base: 0, total, peak: total, resets: 0, samples: 10, closed: false, ...more,
})
const five = { duration: 18000 }, day = 24 * hour, W = T + 7 * day
const cycleCases = [
  ['只有一个来源', [cyc('a', 1, W, 0, 160, 40, { closed: true }), cyc('a', 2, W + 7 * day, 170, 200, 5)]],
  ['同一周期取累计最大的，不相加', [cyc('a', 1, W, 0, 20, 40), cyc('b', 9, W + 30_000, 5, 90, 62)]],
  ['用重置卡后关机，另一台接着看到的消耗要算进去', [cyc('a', 1, W, 0, 50, 90, { base: 85, segment: 5, lastUsed: 5, peak: 85, resets: 1 }), cyc('b', 4, W, 60, 100, 35)]],
  ['用重置卡前就关机的那台，不影响结果', [cyc('a', 1, W, 0, 100, 120, { base: 85, segment: 35, lastUsed: 35, peak: 85, resets: 1 }), cyc('b', 4, W, 0, 40, 80)]],
  ['一台关机没看到新周期，仍要算已结束', [cyc('a', 1, W, 0, 20, 40), cyc('b', 1, W, 0, 160, 70, { closed: true }), cyc('b', 2, W + 7 * day, 170, 180, 3)]],
  ['都没看到结尾：尾部缺失，不管有没有封账', [cyc('a', 1, W, 0, 20, 40, { closed: true }), cyc('a', 2, W + 7 * day, 170, 180, 3), cyc('b', 1, W, 0, 90, 60)]],
  ['5 小时窗口相差超过 20 分钟是两轮，token 时间段不重叠', [cyc('a', 1, T + 5 * hour, 0, 2, 30, five), cyc('b', 1, T + 5 * hour + 21 * m, 1, 3, 30, five)]],
  ['同一台机器上的两个来源看到同一周期', [cyc('a', 1, W, 0, 20, 40), cyc('a', 2, W, 0, 30, 44, { ref: '2' })]],
  ['只有一边有重置时间：看是否落在这个周期里', [cyc('a', 1, null, 10, 20, 40, { duration: null }), cyc('b', 1, W, 40, 60, 45), cyc('a', 2, null, 400, 420, 8, { duration: null })]],
  ['都没有重置时间：看重叠', [cyc('a', 1, null, 0, 20, 40, { duration: null }), cyc('b', 1, null, 10, 30, 45, { duration: null }), cyc('b', 2, null, 400, 420, 8, { duration: null })]],
]
files['cycles-merge.json'] = cycleCases.map(([name, rows]) => ({ name, rows, merged: mergeCycles(rows) }))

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
