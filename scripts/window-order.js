ObjC.import('CoreGraphics')
ObjC.bindFunction('CFMakeCollectable', ['id', ['void *']])
function judge(all, pid, other) {
  if (!all.some(w => w.owner === 'Dock' || w.owner === 'Window Server')) return 'NOT THE SCREEN SESSION'
  if (!pid) {
    if (!all.some(w => w.owner === 'Window Server' && w.layer === 24 && w.alpha > 0)) return 'NO MENU BAR, a window may be in full screen'
    return 'READABLE ' + all.length
  }
  const large = w => w.pid === pid && w.b.Height > 200 && w.b.Width > 200 && w.alpha > 0
  if (all.filter(large).length > 1) return 'NO PROOF, the copy shows more than one large window'
  const mine = all.findIndex(w => large(w) && w.alpha > 0.9)
  if (mine < 0) return 'NO MESSAGE'
  const m = all[mine].b
  const hits = w => w.b.X < m.X + m.Width && w.b.X + w.b.Width > m.X && w.b.Y < m.Y + m.Height && w.b.Y + w.b.Height > m.Y
  const theirs = w => w.owner === other && w.layer === 0 && w.alpha > 0 && w.b.Height > 100
  const above = all.slice(0, mine).filter(w => w.alpha > 0 && w.pid !== pid && w.owner !== 'Window Server' && w.owner !== 'Dock' && hits(w))
  if (above.some(theirs)) return 'BEHIND ' + other
  if (above.length) return 'COVERED by ' + above.map(w => w.owner + ' layer ' + w.layer).join(', ')
  const under = all.slice(mine + 1).filter(w => theirs(w) && hits(w)).length
  if (!under) return 'NO PROOF, no ' + other + ' window lies under the message'
  return 'IN FRONT, layer ' + all[mine].layer + ', ' + other + ' windows partly under it: ' + under
}
function questions(all) {
  const asks = ['UserNotificationCenter', 'SecurityAgent', 'CoreServicesUIAgent', 'universalAccessAuthWarn', 'coreautha', 'coreauthd', 'LocalAuthenticationRemoteService']
  const open = all.filter(w => asks.includes(w.owner) && w.alpha > 0 && w.b.Height > 60 && w.b.Width > 100)
  return open.length ? 'QUESTION from ' + open.map(w => w.owner).join(', ') : 'NO QUESTION'
}
function count(all, other) {
  return 'WINDOWS ' + all.filter(w => w.owner === other && w.layer === 0 && w.alpha > 0 && w.b.Height > 100).length
}
function middle(all, other, screen) {
  const x = screen.X + screen.Width / 2, y = screen.Y + screen.Height / 2
  const over = all.some(w => w.owner === other && w.layer === 0 && w.alpha > 0 && w.b.X <= x && w.b.X + w.b.Width >= x && w.b.Y <= y && w.b.Y + w.b.Height >= y)
  return over ? 'MIDDLE COVERED' : 'MIDDLE FREE'
}
function run(argv) {
  if (argv[0] === 'made-up-questions') return questions(JSON.parse(argv[1]))
  if (argv[0] === 'made-up') return judge(JSON.parse(argv[1]), Number(argv[2]), argv[3])
  if (argv[0] === 'made-up-count') return count(JSON.parse(argv[1]), argv[2])
  const list = $.CFMakeCollectable($.CGWindowListCopyWindowInfo(1 | 16, 0))
  if (list.isNil() || !list.count) return 'NO LIST'
  const all = []
  for (let i = 0; i < list.count; i++) {
    const w = list.objectAtIndex(i), get = k => ObjC.deepUnwrap(w.objectForKey(k))
    all.push({ pid: get('kCGWindowOwnerPID'), owner: get('kCGWindowOwnerName'), layer: get('kCGWindowLayer'), alpha: get('kCGWindowAlpha'), b: get('kCGWindowBounds') })
  }
  if (argv[0] === 'questions') return questions(all)
  if (argv[0] === 'place') {
    const mine = all.filter(w => w.pid === Number(argv[1]) && w.b.Height > 200 && w.b.Width > 200 && w.alpha > 0.9)
    return mine.length === 1 ? [mine[0].b.X, mine[0].b.Y, mine[0].b.Width, mine[0].b.Height].map(Math.round).join(',') : 'NO PLACE, large windows: ' + mine.length
  }
  if (argv[0] === 'count') return count(all, argv[1])
  if (argv[0] === 'middle') {
    const s = $.CGDisplayBounds($.CGMainDisplayID())
    return middle(all, argv[1], { X: s.origin.x, Y: s.origin.y, Width: s.size.width, Height: s.size.height })
  }
  return judge(all, Number(argv[0]), argv[1])
}
