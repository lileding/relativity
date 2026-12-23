// Run with node --test and playwright-core available on NODE_PATH.
const { test } = require('node:test')
const assert = require('node:assert/strict')
const { chromium } = require('playwright-core')
const { pathToFileURL } = require('node:url')
const path = require('node:path')

test('isolated transcript: rendering, incremental updates, scrolling and actions', async t => {
  const browser = await chromium.launch({
    executablePath: process.env.CHROME_PATH || '/Applications/Google Chrome.app/Contents/MacOS/Google Chrome',
    chromiumSandbox: true,
  })
  t.after(() => browser.close())
  const page = await browser.newPage({ viewport: { width: 940, height: 680 } })
  const errors = []
  page.on('pageerror', e => errors.push(e.message))
  await page.addInitScript(() => {
    window.events = []
    window.webkit = { messageHandlers: { transcript: { postMessage: event => events.push(event) },
      stepText: {postMessage: async ({id}) => 'details for ' + id} } }
  })
  await page.goto(pathToFileURL(path.join(__dirname, '../RelativityCore/Sources/RelativityCore/Transcript/index.html')).href)
  const apply = packet => page.evaluate(message => window.transcript.apply(message), packet)
  const first = { id: 'msg:a', role: 'assistant', text: '## Review\n\n|a|b|\n|---|---|\n|x\\|y|z|\n\n```c\nint x = 0;\n```\n<img src=x onerror=alert(1)> [bad](javascript:alert(1)) ![external](https://example.org/x)' }
  const second = { id: 'msg:b', role: 'assistant', text: 'stream' }
  await apply({reset:true, entries:[first, second], online:true, scale:1, dark:false})
  const typography = () => page.evaluate(() => {
    const size = selector => parseFloat(getComputedStyle(document.querySelector(selector)).fontSize)
    const style = getComputedStyle(document.querySelector('.assistant'))
    return [size('.assistant'), size('pre code'), style.fontFamily.includes('Google Sans Code'),
      style.fontFamily.includes('PingFang SC'), style.fontVariantLigatures]
  })
  assert.deepEqual(await typography(), [15, 13.125, true, true, 'none'])
  assert.equal(await page.locator('td').first().textContent(), 'x|y')
  assert.equal(await page.locator('img, a, script:not([src])').count(), 0)
  assert.equal(await page.locator('pre code span').count() > 0, true)
  await page.getByRole('button', { name: 'Copy code' }).click()
  assert.equal(await page.evaluate(() => events.some(e => e.action === 'copyCode' && e.text.trim() === 'int x = 0;')), true)
  await page.evaluate(() => window.firstNode = document.querySelector('pre'))
  await apply({entries:[{...second,text:'done'}],dark:true,scale:1.4})
  assert.deepEqual(await typography(), [21, 18.375, true, true, 'none'])
  assert.equal(await page.evaluate(() => firstNode === document.querySelector('pre')), true)
  assert.equal(await page.locator('main').innerText().then(s => s.includes('done')),true)
  await apply({entries:[],remove:['msg:b']})
  assert.equal((await page.locator('main').innerText()).includes('done'),false)
  const run = {id:'run:1',role:'activity',steps:Array.from({length:100},(_,i)=>({title:'Read '+i,status:'completed',text:'details'}))}
  await apply({reset:true,entries:[run]})
  assert.equal(await page.locator('details[open]').count(),0)
  await page.locator('summary').first().click()
  await page.locator("details details").first().waitFor({state:"attached"})
  assert.equal(await page.locator('details details').count(),100)
  const started = Date.now()
  await apply({reset:true,entries:Array.from({length:1000},(_,i)=>({...second,id:'m'+i,text:'中文 **text** '+i}))})
  await page.waitForFunction(() => innerHeight + scrollY >= document.body.scrollHeight - 48)
  t.diagnostic('1000 entries including layout: '+(Date.now()-started)+'ms')
  await page.evaluate(() => window.scrollTo(0,300))
  await page.waitForFunction(() => events.some(e => e.action==='scrollStateChanged' && !e.pinned))
  await apply({entries:[second]})
  assert.equal(await page.evaluate(() => window.scrollY),300)
  await apply({scrollToBottom:true})
  await page.waitForFunction(() => window.scrollY > 300)
  await page.setViewportSize({width:375,height:650})
  await apply({reset:true,entries:[first,{...second,text:'a'.repeat(500)}]})
  assert.equal(await page.evaluate(() => document.documentElement.scrollWidth <= innerWidth),true)
  await apply({reset:true,online:true,entries:[{role:'question',id:'ask:2',text:'Choose',resolved:false}]})
  assert.equal(await page.locator('.question button, .question li').count(),0)
  await apply({entries:[{role:'question',id:'ask:2',text:'Answered · Choose',resolved:true}]})
  assert.equal(await page.locator('.question button, .question li').count(),0)

  const history = Array.from({length:50},(_,i)=>({...second,id:'history'+i,text:'Row '+i}))
  await apply({reset:true,entries:history,topInset:110,bottomInset:140,mobile:true})
  const lastBottom = () => page.evaluate(() => innerHeight-document.querySelector('main').lastChild.getBoundingClientRect().bottom)
  assert.ok(await lastBottom() >= 140)
  await apply({bottomInset:230})
  assert.ok(await lastBottom() >= 230)
  await apply({reset:true,entries:history,anchor:'history20',offset:100,mobile:true,topInset:110,bottomInset:140})
  const savedTop = () => page.locator('[data-id="history20"]').evaluate(row=>row.getBoundingClientRect().top)
  assert.ok(Math.abs(await savedTop()-100)<1)
  // WebKit may restore an old scroll offset just after attaching the page.
  await page.evaluate(() => window.scrollTo(0,0))
  await page.waitForTimeout(150)
  assert.ok(Math.abs(await savedTop()-100)<1)
  await apply({bottomInset:220})
  assert.ok(Math.abs(await savedTop()-100)<1)
  await page.evaluate(() => { window.dispatchEvent(new Event('touchstart')); window.scrollTo(0,50) })
  await page.waitForTimeout(150)
  assert.equal(await page.evaluate(() => window.scrollY),50)
  await apply({reset:true,entries:[],topInset:0,bottomInset:0})

  // Right-aligned bubbles and inter-row gaps can leave the viewport centre empty.
  const bubbles = Array.from({length:50},(_,i)=>({role:'user', id:'user:'+i, text:'short'}))
  await apply({reset:true,scale:1,entries:bubbles})
  await page.evaluate(() => {
    document.documentElement.style.overflowAnchor = 'none'
    window.target = document.querySelectorAll('article')[10]
    window.scrollBy(0,target.getBoundingClientRect().top - 15)
  })
  await page.waitForFunction(() => events.at(-1)?.pinned===false)
  const top = () => page.evaluate(() => target.getBoundingClientRect().top)
  const before = await top()
  await apply({entries:[{...bubbles[0],text:'long '.repeat(120)}]})
  assert.ok(Math.abs(await top()-before)<1, 'upstream edits must preserve the reading position')
  await apply({hasOlder:true})
  await page.evaluate(() => window.scrollTo(0,20))
  await page.waitForFunction(() => events.some(e => e.action === 'older'), null, {timeout:2000})
  const anchor = await top()
  await apply({entries:[{...first,id:'old'}],order:['old',...bubbles.map(b=>b.id)],hasOlder:false})
  assert.ok(Math.abs(await top()-anchor)<1, 'prepending must preserve the anchor')
  await apply({reset:true,online:true,entries:[{id:'run',role:'activity',steps:[
    {id:'tool',title:'Expand me',text:'preview',status:'completed',hasDetail:true}]}]})
  await page.locator('summary').first().click()
  await page.locator('details details summary').click()
  await page.waitForFunction(() => events.some(e=>e.action==='detail' && e.id==='tool'),null,{timeout:2000})
  // The previous first activity gets a new run ID when older tools join it.
  const step = {id:'kept',title:'Edit',text:'content',status:'completed'}
  const activity = {id:'run:9',role:'activity',steps:[step]}
  await apply({reset:true,entries:[activity,...bubbles]})
  await page.locator('summary').first().click()
  await page.locator('details details summary').click()
  await page.evaluate(() => { window.target = document.querySelector('article'); window.scrollTo(0,10) })
  await page.waitForFunction(() => scrollY === 10)
  const runTop = await top()
  const joined = {id:'run:7',role:'activity',steps:[{...step,id:'new'},step]}
  await apply({entries:[first,joined],remove:[activity.id],order:[first.id,joined.id,...bubbles.map(b=>b.id)]})
  assert.ok(await page.evaluate(() => target.isConnected), 'preserve the joined activity')
  assert.ok(Math.abs(await top()-runTop)<1)
  assert.equal(await page.locator('details details[open]').count(),1)
  await apply({reset:true,entries:bubbles,hasOlder:true,mobile:true})
  await page.evaluate(() => { window.events=[]; window.scrollTo(0,0) })
  await page.waitForTimeout(150)
  assert.ok(await page.evaluate(() => scrollY > 0 && !events.some(e=>e.action==='older')))
  await page.evaluate(() => { window.dispatchEvent(new Event('touchstart')); window.scrollTo(0,0) })
  await page.waitForFunction(() => events.some(e=>e.action==='older'),null,{timeout:2000})
  assert.deepEqual(errors,[])
})

test('touch transcript keeps controls tappable and isolates wide content', async t => {
  const browser = await chromium.launch({
    executablePath: process.env.CHROME_PATH || '/Applications/Google Chrome.app/Contents/MacOS/Google Chrome',
    chromiumSandbox: true,
  })
  t.after(() => browser.close())
  const page = await browser.newPage({ viewport: { width: 320, height: 600 }, hasTouch: true, isMobile: true })
  await page.addInitScript(() => {
    window.events = []
    window.webkit = { messageHandlers: { transcript: { postMessage: event => events.push(event) },
      stepText: {postMessage: async ({id}) => 'details for ' + id} } }
  })
  await page.goto(pathToFileURL(path.join(__dirname, '../RelativityCore/Sources/RelativityCore/Transcript/index.html')).href)
  const apply = packet => page.evaluate(message => window.transcript.apply(message), packet)
  const table = '| Left | Centre | Right |\n| :--- | :---: | ---: |\n| primary \\| alternate | ' + '多行内容'.repeat(15) + ' | 42 |'
  const text = table + '\n\n```swift\n' + 'let value = 42; '.repeat(18) + '\n```'
  await apply({ reset:true, dark:true, online:true, mobile:true, scale:17/15, entries:[
    {role:'assistant', id:'msg:a', text:text+'\n\n中文 `vm_fault`'},
    {role:'activity', id:'run:a', steps:[{id:'s1', title:'Read file', text:'ok', status:'completed', path:'a', diff:true}]},
    {role:'question', id:'ask:1', text:'Continue?'}
  ]})
  const mobileSizes = () => page.evaluate(() => {
    const style = selector => getComputedStyle(document.querySelector(selector))
    return ['.assistant', 'p code', 'pre code', '.activity'].map(s => +parseFloat(style(s).fontSize).toFixed(2))
      .concat(parseFloat(style('.assistant').lineHeight))
  })
  assert.deepEqual(await mobileSizes(), [17, 17, 16, 15, 28.05])
  assert.deepEqual(await page.locator('td').evaluateAll(cells => cells.map(c => c.align)), ['left','center','right'])
  assert.equal(await page.locator('td').first().textContent(), 'primary | alternate')
  const height = async () => (await page.locator('tr').last().boundingBox()).height
  const before = await height()
  await apply({scale:1.4})
  assert.deepEqual(await mobileSizes(), [21, 21, 19.76, 18.53, 34.65])
  assert.ok(await height() > before)
  await page.locator('summary').first().tap()
  await page.locator('details details summary').tap()
  await page.getByText('Open file').tap()
  await page.getByText('Open diff').tap()
  assert.equal(await page.locator('.question button').count(),0)
  assert.deepEqual(await page.evaluate(() => events.map(e => e.action).filter(a => /^(open|answer)/.test(a))),
    ['openFile','openDiff'])
  for (const width of [320, 820]) {
    await page.setViewportSize({width, height:480})
    assert.ok(await page.evaluate(() => document.documentElement.scrollWidth <= innerWidth))
    assert.ok(await page.locator('summary,button').evaluateAll(nodes => nodes.every(n => n.offsetHeight >= 44 && n.offsetWidth >= 44)), 'touch targets must be at least 44pt')
  }
  await apply({reset:true,scale:17/15,entries:[
    {id:'a',role:'assistant',text:'First\n\nSecond\n\n$$x$$'},
    {id:'steps',role:'activity',steps:[{id:'s',title:'Read',status:'completed'}]},
    {id:'user',role:'user',text:'Continue'}
  ]})
  await page.locator('.math svg').waitFor()
  const spacing = () => page.evaluate(()=>{
    const style = selector => getComputedStyle(document.querySelector(selector))
    const formula = style('.math.display')
    return [style('p').marginBottom,style('.activity').marginTop,style('.user').marginTop,
      +((parseFloat(formula.marginTop)+parseFloat(formula.paddingTop))/parseFloat(formula.fontSize)).toFixed(2),
      style('p').fontSize,style('p').lineHeight]
  })
  const tablet = ['12px','12px','24px',0.75,'17px','28.05px']
  assert.deepEqual(await spacing(),tablet)
  await apply({phone:true})
  assert.deepEqual(await spacing(),['6px','6px','12px',0.35,'17px','28.05px'])
  assert.ok(await page.locator('summary,button').evaluateAll(nodes=>nodes.every(n=>n.offsetHeight>=44 && n.offsetWidth>=44)))
  await page.setViewportSize({width:375,height:680})
  await apply({phone:false})
  assert.deepEqual(await spacing(),tablet)
})

test('session images, file previews and scroll bridge traffic', async t => {
  const browser = await chromium.launch({
    executablePath: process.env.CHROME_PATH || '/Applications/Google Chrome.app/Contents/MacOS/Google Chrome',
    chromiumSandbox: true,
  })
  t.after(() => browser.close())
  const page = await browser.newPage({viewport:{width:800,height:600}})
  await page.addInitScript(() => {
    window.events = []
    window.webkit = {messageHandlers:{
      transcript:{postMessage:event => events.push(event)},
      thumbnail:{postMessage:async event => {
        events.push({action:'thumbnail', ...event})
        return 'data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII='
      }}
    }}
  })
  await page.goto(pathToFileURL(path.join(__dirname, '../RelativityCore/Sources/RelativityCore/Transcript/index.html')).href)
  await page.evaluate(() => {
    const entries = Array.from({length:150},(_,i)=>({role:'assistant',id:'msg:'+i,messageID:String(i),text:'Line '+i}))
    entries[0].text = '![older](earlier.png)'
    entries.at(-1).text = '![preview](/Users/example/work/My%20Screenshot.png) [archive](shots.zip) ![external](https://example.org/no.png) [bad](file:///tmp/x)'
    window.transcript.apply({reset:true,online:true,entries})
  })
  await page.waitForFunction(()=>document.querySelector('article:last-child img')?.naturalWidth===1,null,{timeout:2500})
  assert.deepEqual(await page.evaluate(()=>events.filter(e=>e.action==='thumbnail').map(e=>[e.id,e.path])),[['149','/Users/example/work/My Screenshot.png']])
  assert.equal(await page.locator('a, img[src^="http"]').count(),0)
  await page.getByText('archive',{exact:true}).click()
  assert.ok(await page.evaluate(()=>events.some(e=>e.action==='preview'&&e.path==='shots.zip'&&e.id==='149')))
  await page.locator('article:last-child img').click()
  assert.ok(await page.evaluate(()=>events.some(e=>e.action==='preview'&&e.id==='149')))
  const count=await page.evaluate(async()=>{
    events.length=0
    for(let i=0;i<45;i++) {
      window.scrollBy(0,-24)
      await new Promise(requestAnimationFrame)
    }
    await new Promise(resolve=>setTimeout(resolve,250))
    return events.filter(e=>e.action==='position').length
  })
  assert.ok(count>0 && count<20, 'position messages: '+count)
  await page.evaluate(() => window.transcript.apply({reset:true,online:true,entries:[
    {role:'assistant',id:'a',messageID:'a',text:'[metrics](metrics.json)'},
    {role:'user',id:'b',messageID:'b',text:'<input>',images:['image-1.png','image-2.png']},
    {role:'user',id:'c',messageID:'c',text:'',images:['image-1.png']}
  ]}))
  await page.waitForFunction(()=>document.querySelectorAll('article.user img').length===3,null,{timeout:2500})
  assert.equal(await page.locator('article.user').first().textContent(),'<input>')
  await page.locator('article.user img').last().click()
  assert.ok(await page.evaluate(()=>events.some(e=>e.action==='preview'&&e.id==='c'&&e.path==='image-1.png')))
  await page.getByText('metrics',{exact:true}).click()
  assert.ok(await page.evaluate(()=>events.some(e=>e.action==='preview'&&e.path==='metrics.json')))
})

test('HTML links open an isolated preview only after a click', async t => {
  const browser = await chromium.launch({
    executablePath: process.env.CHROME_PATH || '/Applications/Google Chrome.app/Contents/MacOS/Google Chrome',
    chromiumSandbox: true
  })
  t.after(() => browser.close())
  const page = await browser.newPage({viewport:{width:375,height:650},offline:true})
  await page.addInitScript(() => {
    window.events = []
    window.webkit = {messageHandlers:{transcript:{postMessage:e => events.push(e)}}}
  })
  await page.goto(pathToFileURL(path.join(__dirname, '../RelativityCore/Sources/RelativityCore/Transcript/index.html')).href)
  const file = '/Users/lileding/Documents/Codex/2026-12-16/ipad/Relativity-Question-Design/Preview.html'
  const label = '打开可交互设计稿，亲自试一下'
  const text = '**['+label+']('+file+')**\n\n[relative](My%20Page.HTM) [site](https://example.org/a.html) ' +
    '[bad](../test.html) [local](file://remote/tmp/a.html) ![no](test.html) <iframe></iframe>'
  await page.evaluate(text => window.transcript.apply({reset:true,online:true,
    entries:[{role:'assistant',id:'msg:a',messageID:'a',text}]}), text)
  assert.equal(await page.locator('button.attachment').count(),2)
  assert.equal(await page.locator('iframe, img').count(),0)
  assert.equal((await page.locator('article').innerText()).includes(file),false)
  assert.equal(await page.evaluate(()=>events.some(e=>['preview','download','thumbnail'].includes(e.action))),false)
  await page.getByRole('button',{name:label,exact:true}).click()
  await page.getByRole('button',{name:'relative',exact:true}).click()
  await page.getByText('site',{exact:true}).click()
  assert.deepEqual(await page.evaluate(()=>events.filter(e=>['preview','download','openLink'].includes(e.action))),[
    {action:'preview',id:'a',path:file},{action:'preview',id:'a',path:'My Page.HTM'},
    {action:'openLink',url:'https://example.org/a.html'}
  ])
})

test('file links in tables keep anchors separate and never load files before a click', async t => {
  const browser = await chromium.launch({
    executablePath: process.env.CHROME_PATH || '/Applications/Google Chrome.app/Contents/MacOS/Google Chrome',
    chromiumSandbox: true,
  })
  t.after(() => browser.close())
  const page = await browser.newPage({ viewport: { width: 375, height: 640 }, isMobile: true, hasTouch: true })
  await page.addInitScript(() => {
    window.events = []
    window.webkit = {messageHandlers:{transcript:{postMessage:event => events.push(event)}}}
  })
  const root = '/home/lileding/projects/dfly-drm/sys/dev/drm/compat-linux/'
  const base = path.join(__dirname, '../RelativityCore/Sources/RelativityCore/Transcript')
  await page.goto(pathToFileURL(path.join(base, 'index.html')).href)
  const text = '| 文件 | 改动 |\n| --- | --- |\n| [linux_fence-array.c]('+root+'linux_fence-array.c#L119) | ANY |\n' +
    '| [linux_fence.c]('+root+'linux_fence.c#L73-L89) | sleep |\n\n' +
    '[build](Makefile) [binary](a%20%23b(1).bin "Binary") [pdf](demo.pdf) [unknown][a]\n\n[a]: plan.dat\n\n' +
    '[unsafe](%2e%2e/file) [bad](javascript:alert) [file](file://remote/tmp/a) [site](https://example.org/p#L9) https://example.org/docs\n\n`[code](a.c)`'
  await page.evaluate(text => window.transcript.apply({reset:true,online:true,mobile:true,
    entries:[{role:'assistant',id:'msg:1',messageID:'1',text}]}), text)
  assert.equal(await page.locator('td .attachment').count(), 2)
  assert.equal(await page.locator('article').innerText().then(s => s.includes('/home/')), false)
  assert.equal(await page.locator('.attachment').count(), 6)
  assert.equal(await page.locator('a').count(), 2)
  assert.equal(await page.evaluate(()=>events.some(e=>e.action==='preview')), false)
  for (const button of await page.locator('.attachment').all()) await button.tap()
  assert.deepEqual(await page.evaluate(()=>events.filter(e=>e.action==='preview').map(e=>[e.path,e.line??null])), [
    [root+'linux_fence-array.c',119],[root+'linux_fence.c',73],['Makefile',null],
    ['a #b(1).bin',null],['demo.pdf',null],['plan.dat',null]
  ])
  await page.evaluate(()=>window.transcript.apply({reset:true,online:true,entries:[
    {role:'user',id:'msg:u',messageID:'u',text:'[source](lib/foo.rs#L9) https://example.org'}
  ]}))
  await page.locator('.user .attachment').tap()
  assert.ok(await page.evaluate(()=>events.some(e=>e.action==='preview'&&e.id==='u'&&e.path==='lib/foo.rs'&&e.line===9)))
  await page.goto(pathToFileURL(path.join(base, 'source.html')).href)
  await page.evaluate(()=>showSource('int a;\n'.repeat(118)+'int target = 0;\n<script>window.injected=1</script>\n'+'// end\n'.repeat(30),'c',119))
  assert.equal(await page.evaluate(()=>window.injected), undefined)
  assert.ok(await page.locator('code .hljs-type, code .hljs-keyword').count() > 0)
  assert.equal(await page.locator('#target').textContent(), '119')
  assert.ok(await page.evaluate(()=>scrollY > 0 && document.querySelector('#target').getBoundingClientRect().top > 0))
  assert.ok((await page.locator('code').textContent()).includes('<script>window.injected=1</script>'))
})

test('continuous history: prefetch, collapsed pages, reverse and lazy detail', async t => {
  const browser = await chromium.launch({
    executablePath: process.env.CHROME_PATH || '/Applications/Google Chrome.app/Contents/MacOS/Google Chrome',
    chromiumSandbox: true
  })
  t.after(() => browser.close())
  const page = await browser.newPage({ viewport: {width:940,height:680} })
  await page.addInitScript(() => {
    window.events = []
    window.webkit = {messageHandlers:{
      transcript:{postMessage: e => events.push(e.action)},
      stepText:{postMessage: async ({id}) => { events.push('stepText'); return 'body ' + id }}
    }}
  })
  await page.goto(pathToFileURL(path.join(__dirname, '../RelativityCore/Sources/RelativityCore/Transcript/index.html')).href)
  const apply = packet => page.evaluate(message => window.transcript.apply(message), packet)
  const step = {id:'t1',title:'tool',status:'completed'}
  const run = {id:'run',role:'activity',steps:[step]}
  const bubbles = Array.from({length:75},(_,i)=>({id:'m'+i,role:'user',text:'m'+i}))
  await apply({reset:true,online:true,hasOlder:true,entries:[run,...bubbles]})
  await page.waitForTimeout(120)
  assert.equal(await page.evaluate(()=>events.includes('older')),false)
  await page.evaluate(()=>window.scrollTo(0,innerHeight*1.5))
  await page.waitForFunction(()=>events.includes('older'),null,{timeout:1200})
  await apply({hasNewer:true,entries:[{...run,steps:[{...step,id:'t0'},step]}]})
  await page.waitForFunction(()=>events.filter(x=>x==='older').length===2,null,{timeout:1200})
  assert.equal(await page.evaluate(()=>events.includes('newer') || events.includes('stepText')),false)
  await apply({hasOlder:false,entries:[{...run,steps:[step]}]})
  await page.locator('summary').first().click()
  assert.equal(await page.evaluate(()=>events.includes('stepText')),false)
  await page.locator('details details summary').click()
  await page.waitForFunction(()=>document.querySelector('pre')?.textContent==='body t1',null,{timeout:1200})
  await page.evaluate(()=>window.scrollTo(0,document.body.scrollHeight-innerHeight*2))
  await page.waitForFunction(()=>events.includes('newer'),null,{timeout:1200})

  // Evicting the bottom of a short window clamps scrollY at the opposite edge.
  // Restoring an anchor must not be interpreted as reversing the user's gesture.
  await apply({reset:true,entries:bubbles,hasOlder:true,hasNewer:false})
  await page.waitForTimeout(100)
  await page.evaluate(()=>{ window.events=[]; window.scrollTo(0,20) })
  await page.waitForFunction(()=>events.includes('older'),null,{timeout:1200})
  const added = {id:'long',role:'assistant',text:'history\n\n'.repeat(20)}
  await apply({entries:[added],remove:bubbles.slice(8).map(e=>e.id),
    order:[added.id,...bubbles.slice(0,8).map(e=>e.id)],hasNewer:true})
  await page.waitForTimeout(120)
  assert.equal(await page.evaluate(()=>events.includes('newer')),false)
  assert.equal(await page.evaluate(()=>events.filter(e=>e==='older').length),2)
})

test('Markdown attachment renders a report without file or network access', async t => {
  const browser = await chromium.launch({
    executablePath: process.env.CHROME_PATH || '/Applications/Google Chrome.app/Contents/MacOS/Google Chrome',
    chromiumSandbox: true
  })
  t.after(() => browser.close())
  const page = await browser.newPage({viewport:{width:375,height:680},colorScheme:'dark'})
  const requests = []
  page.on('request', req => { if (/^https?:/.test(req.url())) requests.push(req.url()) })
  const url = pathToFileURL(path.join(__dirname, '../RelativityCore/Sources/RelativityCore/Transcript/source.html')).href
  const text = '# 调用清单\n\n| 位置 | 类型 | 回调 | 说明 |\n|---|---|---|---|\n' +
    '| [linux_fence.c:73](/project/linux_fence.c#L73) | immediate | `signal` | 复核 |\n'.repeat(470) +
    '\n```c\nint value;\n```\n\n[web](https://example.org) ![outside](https://example.org/image)\n\n' +
    '<script>window.injected = 1</script>\n\n[file](file:///etc/passwd) [bad](javascript:alert)'
  await page.goto(url)
  await page.evaluate(text => showMarkdown(text, 17), text)
  assert.equal(await page.locator('h1').innerText(), '调用清单')
  assert.equal(await page.locator('tbody tr').count(), 470)
  assert.equal(await page.locator('td').first().innerText(), 'linux_fence.c:73')
  const reference = page.locator('td .attachment').first()
  await reference.click()
  assert.equal(await page.locator('.destination').first().innerText(), '/project/linux_fence.c#L73')
  assert.equal(page.url(), url)
  await reference.click()
  assert.equal(await page.locator('.destination').first().isVisible(), false)
  assert.equal(await page.locator('.table').evaluate(el => el.scrollWidth > el.clientWidth), true)
  assert.equal(await page.evaluate(() => document.documentElement.scrollWidth <= innerWidth), true)
  assert.equal(await page.locator('a[href="https://example.org"]').count(), 1)
  assert.equal(await page.locator('img,iframe,a[href^="file:"],a[href^="javascript:"],#numbers').count(), 0)
  assert.ok(await page.locator('pre .hljs-type,pre .hljs-keyword').count())
  assert.equal(await page.evaluate(() => window.injected), undefined)
  assert.deepEqual(requests, [])
  assert.equal(await page.locator('html.dark').count(), 1)
  await page.goto(url)
  await page.evaluate(text => showSource(text,'md',0,17), text)
  assert.equal(await page.locator('table').count(), 0)
  assert.equal(await page.locator('code').textContent(), text)
})

test('offline TeX in streaming messages and Markdown reports', async t => {
  const browser = await chromium.launch({
    executablePath: process.env.CHROME_PATH || '/Applications/Google Chrome.app/Contents/MacOS/Google Chrome',
    chromiumSandbox: true
  })
  t.after(() => browser.close())
  const page = await browser.newPage({viewport:{width:375,height:680}})
  page.setDefaultTimeout(4500)
  const errors = []
  page.on('pageerror', error => errors.push(error.message))
  page.on('request', request => { if (!request.url().startsWith('file:')) errors.push(request.url()) })
  await page.addInitScript(() => {
    window.events = []
    window.webkit = {messageHandlers:{transcript:{postMessage:packet=>events.push(packet)}}}
    window.addEventListener('securitypolicyviolation', event => events.push({violation:event.violatedDirective}))
  })
  const open = name => page.goto(pathToFileURL(path.join(__dirname,
    '../RelativityCore/Sources/RelativityCore/Transcript',name+'.html')).href)
  await open('index')
  const send = text => page.evaluate(text => transcript.apply({entries:[{id:'a',role:'assistant',text}]}), text)
  const literal = 'Price $5 to $10 and \\$3. $HOME\n\n`$code$`\n\n```tex\n\\[x\\]\n```\n\n'
  const sample = String.raw`\[
\forall n\in\mathbb N,\quad Q(F^n(x))=Q(F^n(y))
\]`
  const svg = page.locator('.math svg')
  await send(literal + sample.slice(0,-2))
  assert.equal(await svg.count(),0)
  assert.equal(await page.locator('script[src*="mathjax"]').count(),0)
  await send(literal + sample)
  await svg.first().waitFor()
  assert.equal(await svg.count(),1)
  assert.equal(await page.locator('pre code').textContent(),'\\[x\\]\n')
  assert.ok(await svg.locator('path').count())
  await page.evaluate(()=>window.firstFormula=document.querySelector('.math svg'))
  const metrics = () => page.evaluate(()=>[firstFormula.getBoundingClientRect().width,
    getComputedStyle(firstFormula.querySelector('g')).fill])
  const [width, ink] = await metrics()
  const message = literal + sample + '\n\n能量 $E=mc^2$ 与 \\(\\dv[2]{x}{t}\\)\n\n' +
    '| 物理 | 数学 |\n|---|---|\n| $\\comm{A}{B}$ | $\\expval{H}$ |\n\n' +
    '$$' + 'x+'.repeat(60) + 'y$$'
  await send(message)
  await svg.nth(5).waitFor()
  const mixed = await page.locator('.assistant p').filter({hasText:'能量'}).evaluate(node=>{
    const selection = getSelection()
    selection.selectAllChildren(node)
    return selection.toString()
  })
  assert.equal(mixed,'能量 $E=mc^2$ 与 \\(\\dv[2]{x}{t}\\)')
  await page.waitForFunction(()=>document.querySelectorAll('.math.selected').length===2)
  await page.evaluate(()=>getSelection().removeAllRanges())
  await page.waitForFunction(()=>!document.querySelector('.math.selected'))
  await page.evaluate(()=>transcript.apply({dark:true,scale:1.5}))
  assert.equal(await page.evaluate(()=>firstFormula === document.querySelector('.math svg')),true)
  const [larger, darkInk] = await metrics()
  assert.ok(Math.abs(larger/width-1.5)<0.02)
  assert.notEqual(ink,darkInk)
  assert.equal(await svg.count(),6)
  assert.equal(await page.locator('td .math svg').count(),2)
  assert.ok(await page.locator('.math.display').last().evaluate(el=>el.scrollWidth>el.clientWidth))
  assert.ok(await page.evaluate(()=>document.documentElement.scrollWidth<=innerWidth))
  await page.getByRole('button',{name:'Copy',exact:true}).click()
  assert.ok(await page.evaluate(text=>events.some(e=>e.action==='copyCode' && e.text===text),message))
  await send(String.raw`$\href{https://example.org}{x}$ $\require{html}$ $\unknown$ <img> $x$`)
  await svg.first().waitFor()
  assert.equal(await svg.count(),1)
  assert.equal(await page.locator('article a,img,iframe,foreignObject').count(),0)
  assert.ok((await page.locator('article').innerText()).includes('\\unknown'))
  await page.evaluate(()=>transcript.apply({reset:true,entries:[
    {id:'user',role:'user',text:'解释 \\(x^2\\) 和 $y$'},
    {id:'a',role:'assistant',text:'long $x+'+'y+'.repeat(80)+'z$'}
  ]}))
  await page.locator('.user .math svg').nth(1).waitFor()
  await page.locator('.assistant .math svg').waitFor()
  assert.equal(await svg.count(),3)
  assert.ok(await page.evaluate(()=>document.documentElement.scrollWidth<=innerWidth))
  await send('Previous\n\\[\nx\n- y\n= 0\n\\]\nNext')
  await page.locator('.assistant .math.display svg').waitFor()
  assert.equal(await page.locator('.assistant li').count(),0)
  await send('$\\xmatrix{x}{100}{1}$ and $x$')
  await page.locator('.assistant .math').last().locator('svg').waitFor()
  assert.equal(await page.locator('.assistant .math svg').count(),1)
  assert.equal(await page.locator('.assistant .math').first().textContent(),'$\\xmatrix{x}{100}{1}$')
  await send('$$\\frac{1}{1+x^2}$$\n\n'.repeat(30))
  await page.locator('.assistant .math svg').nth(29).waitFor()
  assert.ok(await page.evaluate(()=>innerHeight + scrollY >= document.body.scrollHeight - 2))
  assert.deepEqual(await page.evaluate(()=>events.filter(e=>e.violation)),[])
  await open('source')
  const report = String.raw`# 物理

\(\vb{E}=-\grad V\) 与 $\bra{\phi}H\ket{\psi}$

$$
\begin{aligned}
\nabla\cdot\mathbf E &= \frac{\rho}{\epsilon_0}\\
\nabla\cdot\mathbf B &= 0
\end{aligned}
$$

\[\begin{pmatrix}1&2\\3&4\end{pmatrix}\]

$\pdv{\psi}{t}$ 与 $\text{能量}\quad E=mc^2$`
  await page.evaluate(text=>showMarkdown(text,17),report)
  await svg.nth(5).waitFor()
  assert.equal(await page.locator('.math.display svg').count(),2)
  const selected = await page.locator('.math').first().evaluate(node=>{
    const selection = window.getSelection()
    selection.selectAllChildren(node)
    return selection.toString()
  })
  assert.equal(selected,'\\(\\vb{E}=-\\grad V\\)')
  await page.locator('.math.selected').waitFor()
  assert.equal(await page.locator('.math.selected .math-source').evaluate(n=>getComputedStyle(n).opacity),'0')
  await page.evaluate(()=>showMarkdown('A\n\nB',17,true))
  assert.equal(await page.locator('p').first().evaluate(n=>getComputedStyle(n).marginBottom),'6px')
  assert.equal(await page.locator('[data-mml-node="merror"]').count(),0)
  assert.deepEqual(await page.evaluate(()=>events.filter(e=>e.violation)),[])
  assert.deepEqual(errors,[])
})

test('Codex directives preserve prose, isolate code and open only the selected message file', async t => {
  const browser = await chromium.launch({
    executablePath: process.env.CHROME_PATH || '/Applications/Google Chrome.app/Contents/MacOS/Google Chrome',
    chromiumSandbox: true
  })
  t.after(() => browser.close())
  const page = await browser.newPage({viewport:{width:320,height:700},offline:true})
  await page.addInitScript(() => {
    window.events = []
    window.webkit = {messageHandlers:{transcript:{postMessage:e => events.push(e)}}}
  })
  await page.goto(pathToFileURL(path.join(__dirname, '../RelativityCore/Sources/RelativityCore/Transcript/index.html')).href)
  const render = text => page.evaluate(text => window.transcript.apply({online:true,mobile:true,phone:true,dark:true,
    entries:[{role:'assistant',id:'msg:a',messageID:'a',text}]}), text)
  const pdf = '/workspace/水波如何记住过去 #1 [a].pdf'
  const output = ':codex-file-citation{path="'+pdf+'" purpose="output"}'
  const article = page.locator('article')
  await render('**PDF 阅读版**\n\n'+output.slice(0,-1))
  assert.equal(await article.locator('.outputs').count(),0)
  assert.doesNotMatch(await article.innerText(),/codex-file|workspace/)
  const text = '**PDF 阅读版**\n\n'+output+'\n\n**Markdown 可编辑版**\n\n'+
    '::codex-file-citation{purpose="output" path="/workspace/水波.md"}\n\n'+output+'\n\n末段。'
  await render(text)
  await render(text)
  assert.equal(await article.locator('.outputs').count(),1)
  assert.equal(await article.locator('.outputs .output').count(),2)
  assert.equal(await article.locator('p').last().innerText(),'末段。')
  assert.doesNotMatch(await article.innerText(),/codex-file|workspace/)
  assert.match(await article.innerText(),/末段。[^]*水波如何记住过去 #1 \[a\].pdf[^]*水波.md/)
  assert.ok(await page.evaluate(()=>document.documentElement.scrollWidth<=innerWidth))
  assert.equal(await page.evaluate(()=>events.some(e=>['preview','thumbnail','openLink'].includes(e.action))),false)
  await article.getByRole('button',{name:'Open 水波.md',exact:true}).click({timeout:2000})
  await article.locator('.outputs .output').first().getByText('Open',{exact:true}).click()
  await article.getByRole('button',{name:'Copy',exact:true}).click()
  assert.deepEqual(await page.evaluate(()=>events.filter(e=>e.action==='preview')),[
    {action:'preview',id:'a',path:'/workspace/水波.md'},{action:'preview',id:'a',path:pdf}
  ])
  const copied = await page.evaluate(()=>events.find(e=>e.action==='copyCode').text)
  assert.doesNotMatch(copied,/codex-file-citation|\/workspace\//)
  assert.match(copied,/\*\*PDF 阅读版\*\*[^]*水波如何记住过去 #1 \[a\].pdf/)
  await article.getByRole('button',{name:'More actions for 水波.md'}).click()
  await article.getByRole('button',{name:'Copy path',exact:true}).click()
  assert.equal(await page.evaluate(()=>events.at(-1).text),'/workspace/水波.md')
  await render('`'+output+'` 与 '+output+'\n\n[paper](https://example.org) $x^2$')
  await article.getByRole('button',{name:'Copy',exact:true}).click()
  assert.equal(await page.evaluate(()=>events.filter(e=>e.action==='copyCode').at(-1).text),
    '`'+output+'` 与 水波如何记住过去 #1 [a].pdf\n\n[paper](https://example.org) $x^2$')
  await render('见 :codex-file-citation{path="src/main.rs" purpose="source" line_range_start=7 line_range_end=11}。\n\n'+
    '::code-comment{file="a.c" start=8 title="[P1] Fix" body="Check {x} <img src=x>"}\n\n'+
    '【F:b.c†L2-L4】 [PDF](sandbox:/tmp/a.pdf) [note](file:///tmp/n%20b.md) [name](codex-file-mention:///tmp/f.md)\n\n'+
    '::codex-inline-vis{file="plot.html"}')
  assert.doesNotMatch(await article.innerText(),/codex-|code-comment|【F:/)
  assert.match(await article.innerText(),/Check \{x\} <img src=x>/)
  assert.equal(await article.locator('img,iframe,a').count(),0)
  for (const control of await article.locator('button.attachment').all()) await control.click()
  assert.deepEqual(await page.evaluate(()=>events.filter(e=>e.action==='preview').slice(2).map(e=>[e.path,e.line??null])),[
    ['src/main.rs',7],['a.c',8],['b.c',2],['/tmp/a.pdf',null],['/tmp/n b.md',null],['/tmp/f.md',null],['plot.html',null]
  ])
  await render('::browser-complete{title="Checked docs"}\n::git-commit{hash="abc123"}\n::created-thread{threadId="123"}\n\n'+
    ':::github-details{summary="Changes" open="true"}\n**important**\n:::\n\n'+
    '<oai-mem-citation>\n<citation_entries>\nMEMORY.md:2-4|note=[one]\n</citation_entries>\n<rollout_ids>\nprivate-id\n</rollout_ids>\n</oai-mem-citation>')
  assert.match(await article.innerText(),/Checked docs[^]*abc123[^]*Changes[^]*important/)
  assert.doesNotMatch(await article.innerText(),/::|rollout|private-id|oai-mem/)
  assert.match(await article.textContent(),/MEMORY.md:2-4/)
  await render(':::writing{title="Reply"}\n**draft**\n:::\n\n:::task-stub{title="Fix"}\nSteps\n:::\n\n'+
    '::automation-update{mode="create" name="Daily" prompt="Check docs"}\n::inbox-item{title="Review" summary="Ready"}\n'+
    '::git-create-pr{title="Patch" url="https://example.org/pr"}\n::scheduled-task-receipt{id=456}')
  assert.match(await article.innerText(),/Reply[^]*draft[^]*Fix[^]*Steps[^]*Daily[^]*Check docs[^]*Ready[^]*Patch[^]*Scheduled task/)
  assert.doesNotMatch(await article.innerText(),/::/)
  assert.equal(await page.evaluate(()=>events.filter(e=>e.action==='openLink').length),0)
  await render('<proposed_plan>\n1. **Review** the patch\n2. Run tests\n</proposed_plan>\n\n'+
    'References \ue200cite\ue202turn1search0\ue202turn1search2\ue201 and \ue200filecite\ue202turn0file0\ue201.\n\n'+
    '`\ue200cite\ue202turn1search0\ue201`')
  assert.equal(await article.locator('details[open] li').count(),2)
  assert.equal(await article.locator('code').innerText(),'\ue200cite\ue202turn1search0\ue201')
  assert.equal(await article.locator('.citation').count(),3)
  assert.equal(await article.locator('a').count(),0)
  assert.doesNotMatch(await article.locator('p').first().innerText(),/turn\d|\ue200/)
  await render('`'+output+'`\n\n~~~\n'+output+'\n~~~\n\n\\'+output+'\n\n:unknown{x=1}\n\n'+
    ':codex-file-citation{path="../outside" purpose="output"}\n\n:codex-file-citation{path="x" path="y"}')
  assert.equal(await article.locator('button.attachment,.outputs').count(),0)
  assert.deepEqual(await article.locator('code').allTextContents(),[output,output+'\n'])
  assert.match(await article.innerText(),/:unknown\{x=1\}/)
})
