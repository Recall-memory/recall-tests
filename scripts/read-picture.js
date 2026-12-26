ObjC.import('AppKit')
ObjC.import('Vision')
function run(argv) {
  const picture = $.NSBitmapImageRep.imageRepWithData($.NSData.dataWithContentsOfFile(argv[0]))
  if (picture.isNil()) return 'NO PICTURE'
  const wide = Number(picture.pixelsWide), high = Number(picture.pixelsHigh), light = []
  for (let i = 1; i < 30; i++) for (let j = 1; j < 30; j++) {
    const c = picture.colorAtXY(Math.floor(wide * i / 30), Math.floor(high * j / 30)).colorUsingColorSpace($.NSColorSpace.sRGBColorSpace)
    light.push(0.2126 * c.redComponent + 0.7152 * c.greenComponent + 0.0722 * c.blueComponent)
  }
  light.sort((a, b) => a - b)
  const middle = light[Math.floor(light.length / 2)]
  const ask = $.VNRecognizeTextRequest.alloc.init
  ask.recognitionLevel = 0
  ask.usesLanguageCorrection = false
  const reader = $.VNImageRequestHandler.alloc.initWithDataOptions($.NSData.dataWithContentsOfFile(argv[0]), $({}))
  if (!reader.performRequestsError($([ask]), null)) return 'NOT READ'
  const lines = []
  for (let i = 0; i < ask.results.count; i++) lines.push(ObjC.unwrap(ask.results.objectAtIndex(i).topCandidates(1).objectAtIndex(0).string))
  const text = lines.join(' ').replace(/[’‘`]/g, "'").replace(/\s+/g, ' ')
  const missing = argv.slice(1).filter(words => !text.includes(words))
  return (middle < 0.35 ? 'DARK' : 'LIGHT') + ' ' + middle.toFixed(2) + ', ' + (missing.length ? 'MISSING: ' + missing.join(' | ') : 'ALL TEXT THERE') + '\n' + text
}
