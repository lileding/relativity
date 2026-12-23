'use strict'
const main = document.querySelector('main')
const rows = new Map()
const statusLine = element('footer')
statusLine.setAttribute('role','status')
document.body.append(statusLine)
const markdown = window.markdownit({ html: false, linkify: true })
const typeset = markdownMath(markdown, () => {
    const position = anchor()
    return () => restore(position)
})
markdown.linkify.set({fuzzyLink:false, fuzzyEmail:false})
const imagePath = /\.(png|jpe?g|gif|webp)$/i
const htmlPath = /\.html?$/i
codexDirectives(markdown)
function validAttachment(path) {
    return path && !path.endsWith('/') && !/^(?:[a-z][\w+.-]*:|\/\/)|[\\\x00-\x1f]|(?:^|\/)\.\.(?:\/|$)/i.test(path)
}
function attachmentPath(url) {
    try {
        const destination = url.split(/[?#]/, 1)[0].replace(/^(?:file:\/\/|sandbox:|codex-file-mention:\/\/)(?=\/)/, '')
        const path = decodeURIComponent(destination)
        return validAttachment(path) ? path : null
    } catch { return null }
}
const validateLink = markdown.validateLink
markdown.validateLink = url => (validateLink(url) || url.startsWith('file:///')) &&
    (/^https?:\/\//i.test(url) || !!attachmentPath(url))
markdown.renderer.rules.image = (tokens, index) => {
    const token = tokens[index]
    const path = attachmentPath(token.attrGet('src'))
    const alt = markdown.utils.escapeHtml(token.content)
    if (!path || !imagePath.test(path)) return alt
    return '<button class="thumbnail" data-path="' + markdown.utils.escapeHtml(path) + '">' + alt + '</button>'
}
// Table alignment is emitted by markdown-it as inline CSS. Use safe HTML attributes under CSP.
for (const name of ['td_open', 'th_open']) {
    markdown.renderer.rules[name] = (tokens, index, options, env, renderer) => {
        const cell = tokens[index]
        const alignment = cell.attrGet('style')?.split(':')[1]
        if (alignment) cell.attrs = [['align', alignment]]
        return renderer.renderToken(tokens, index, options)
    }
}

function post(action, payload = {}) {
    window.webkit?.messageHandlers?.transcript?.postMessage({action, ...payload})
}

function element(tag, text) {
    const node = document.createElement(tag)
    if (text !== undefined) node.textContent = text
    return node
}

function button(label, handler) {
    const control = element('button', label)
    control.onclick = handler
    return control
}

function iconButton(label, path, handler) {
    const control = button('', handler)
    control.title = label
    control.setAttribute('aria-label', label)
    const svg = document.createElementNS('http://www.w3.org/2000/svg', 'svg')
    svg.setAttribute('viewBox', '0 0 24 24')
    svg.setAttribute('aria-hidden', 'true')
    const outline = document.createElementNS(svg.namespaceURI, 'path')
    outline.setAttribute('d', path)
    svg.append(outline)
    control.append(svg)
    return control
}

function copyButton(label, text) {
    return iconButton(label, 'M8 7V5Q8 2 11 2H19Q22 2 22 5V13Q22 16 19 16H17 M5 8H13Q16 8 16 11V19Q16 22 13 22H5Q2 22 2 19V11Q2 8 5 8Z',
        () => post('copyCode', {text}))
}

// A placeholder reserves its final size before the native thumbnail arrives.
const waitingImages = new Set()
let inFlight = 0
function loadImages() {
    while (online && waitingImages.size && inFlight < 2) {
        const control = waitingImages.values().next().value
        waitingImages.delete(control)
        if (!control.isConnected) continue
        mediaObserver.unobserve(control)
        inFlight++
        loadThumbnail(control).finally(() => { inFlight--; loadImages() })
    }
}
async function loadThumbnail(control) {
    try {
        const src = await window.webkit.messageHandlers.thumbnail.postMessage(control.attachment)
        if (!control.isConnected) return
        const image = new Image()
        image.alt = control.textContent
        image.decoding = 'async'
        image.src = src
        await image.decode()
        if (control.isConnected) control.replaceChildren(image)
    } catch {
        control.textContent = 'Preview unavailable · ' + control.attachment.path.split('/').pop()
    }
}
const mediaObserver = new IntersectionObserver(entries => {
    for (const {target, isIntersecting} of entries) {
        if (isIntersecting) waitingImages.add(target)
        else waitingImages.delete(target)
    }
    loadImages()
}, {rootMargin:'400px'})

// Defer expensive highlighting off screen. Plain code already has its final geometry.
const codeObserver = new IntersectionObserver(entries => {
    for (const {target, isIntersecting} of entries) {
        if (!isIntersecting || !target.isConnected) continue
        codeObserver.unobserve(target)
        target.innerHTML = hljs.highlight(target.textContent, {language:target.dataset.language}).value
    }
}, {rootMargin:'160px'})
function release(row) {
    for (const control of row.querySelectorAll('.thumbnail')) {
        mediaObserver.unobserve(control)
        waitingImages.delete(control)
    }
    for (const code of row.querySelectorAll('code[data-language]')) codeObserver.unobserve(code)
}

function observeImage(control, id, path) {
    control.attachment = {id, path}
    control.onclick = () => post('preview', control.attachment)
    control.title = path.split('/').pop()
    if (!control.textContent) control.textContent = control.title
    mediaObserver.observe(control)
}

function renderUser(row, entry) {
    const previous = row.querySelectorAll('.math')
    row.replaceChildren()
    if (entry.images?.length) {
        const images = element('div')
        images.className = 'input-images'
        row.append(images)
        for (const path of entry.images) {
            const control = element('button', 'Image')
            control.className = 'thumbnail'
            images.append(control)
            observeImage(control, entry.messageID, path)
        }
    }
    if (entry.text) {
        const body = element('div', entry.text)
        if (/\[.*?\]|https?:\/\/|\$|\\[\[(]/i.test(entry.text)) {
            const inline = markdown.renderInline(entry.text)
            if (inline.includes('<a ') || inline.includes('<span class="math')) {
                body.innerHTML = inline
                for (const image of body.querySelectorAll('.thumbnail')) image.replaceWith(image.textContent)
                bindLinks(body, entry.messageID)
            }
        }
        row.append(body)
        typeset(body, previous)
    }
}

function renderMarkdown(row, text, id) {
    const previous = row.querySelectorAll('.math')
    const directives = []
    row.innerHTML = markdown.render(text, {directives})
    if (directives.length) showCodexResults(row, id, directives)
    for (const code of row.querySelectorAll('pre > code')) {
        const source = code.textContent
        const language = code.className.replace(/^language-/, '')
        if (language && hljs.getLanguage(language) && source.length < 80000) {
            if (source.length < 256) code.innerHTML = hljs.highlight(source, {language}).value
            else {
                code.dataset.language = language
                codeObserver.observe(code)
            }
        }
        const frame = element('figure')
        const header = element('figcaption')
        const copy = copyButton('Copy code', source)
        header.append(element('span', language || 'Code'), copy)
        const pre = code.parentNode
        pre.replaceWith(frame)
        frame.append(header, pre)
    }
    for (const table of row.querySelectorAll('table')) {
        const wrapper = element('div')
        wrapper.className = 'table'
        table.replaceWith(wrapper)
        wrapper.append(table)
    }
    for (const control of row.querySelectorAll('.thumbnail')) {
        observeImage(control, id, control.dataset.path)
    }
    bindLinks(row, id)
    typeset(row, previous)
    const copy = copyButton('Copy', text)
    if (directives.length) copy.onclick = () => post('copyCode',{text:copyCodexReply(markdown,text)})
    row.append(copy)
}

function bindLinks(row, id) {
    for (const link of row.querySelectorAll('a')) {
        const href = link.getAttribute('href')
        const path = attachmentPath(href)
        if (path) {
            const target = {id, path}
            const anchor = href.match(/#L([1-9]\d*)(?:C\d+)?(?:-L?\d+(?:C\d+)?)?$/i)
            if (anchor && Number.isSafeInteger(+anchor[1])) target.line = +anchor[1]
            const control = button(link.textContent || path.split('/').pop(), () => post('preview', target))
            control.className = 'attachment'
            if (htmlPath.test(path)) {
                const icon = element('span', '</>')
                icon.setAttribute('aria-hidden', 'true')
                control.prepend(icon)
            }
            control.title = path.split('/').pop()
            link.replaceWith(control)
            continue
        }
        link.onclick = event => {
            event.preventDefault()
            post('openLink', {url: link.href})
        }
    }
}

function renderRun(row, entry) {
    row.stepIDs = entry.steps.map(step => step.id)
    const run = element('details')
    const failed = entry.steps.filter(s => s.status === 'failed').length
    const active = entry.steps.find(s => !['completed','failed'].includes(s.status))
    const label = active ? active.title : entry.steps.length + (entry.steps.length === 1 ? ' step' : ' steps')
    const summary = element('summary', label + (failed ? ' · ' + failed + ' failed' : ''))
    if (failed) summary.className = 'failed'
    run.append(summary)
    const expanded = new Set(Array.from(row.querySelectorAll('details details[open]'), node => node.dataset.id))
    function populate() {
        if (!run.open || run.children.length > 1) return
        for (const step of entry.steps) {
            const detail = element('details')
            detail.dataset.id = step.id
            const title = element('summary', step.title + ' · ' + step.status)
            if (step.status === 'failed') title.className = 'failed'
            detail.append(title)
            detail.ontoggle = () => {
                if (!detail.open || detail.children.length > 1) return
                if (step.hasDetail && online) post('detail', {id:step.id})
                const output = element('pre')
                detail.append(output)
                window.webkit.messageHandlers.stepText.postMessage({id:step.id})
                    .then(text => { output.textContent = text })
                    .catch(() => { output.textContent = 'Step unavailable' })
                if (step.path) detail.append(button('Open file', () => post('openFile', {id:step.id})))
                if (step.diff) detail.append(button('Open diff', () => post('openDiff', {id:step.id})))
                for (const control of detail.querySelectorAll('button')) control.disabled = !online
            }
            detail.open = expanded.has(step.id)
            run.append(detail)
        }
    }
    run.ontoggle = populate
    run.open = row.firstElementChild?.open ?? false
    populate()
    row.replaceChildren(run)
}

function render(entry, order) {
    let row = rows.get(entry.id)
    if (!row) {
        row = element('article')
        row.dataset.id = entry.id
        rows.set(entry.id, row)
        if (!order) main.append(row)
    }
    if (row.className === 'assistant' || row.className === 'user') release(row)
    row.className = entry.role
    switch (entry.role) {
    case 'user': renderUser(row, entry); break
    case 'assistant': renderMarkdown(row, entry.text, entry.messageID); break
    case 'activity': renderRun(row, entry); break
    case 'question':
        row.replaceChildren(element('p', entry.text))
        break
    default: row.textContent = entry.text
    }
    if (entry.hasDetail) row.append(button('Show more', () => post('detail', {id:entry.messageID})))
}

let pinned = true
let online = false
// iOS can restore the old scroll offset after the first WebKit layout.
let following = false
for (const event of ['touchstart', 'pointerdown', 'wheel', 'keydown']) {
    window.addEventListener(event, () => { following = false }, {passive:true})
}
let topInset = 0
let hasOlder = false
let hasNewer = false
const olderButton = iconButton('Load earlier messages', 'M5 15L12 8L19 15', () => {
    pin(false)
    direction = 'older'
    post('older')
})
const newerButton = iconButton('Load newer messages', 'M5 9L12 16L19 9', () => {
    direction = 'newer'
    post('newer')
})
function pin(value) {
    if (pinned === value) return
    pinned = value
    if (pinned) { clearTimeout(positionTimer); positionTimer = null; lastAnchor = null }
    post('scrollStateChanged', {pinned})
}
// A prepend can land near the bottom after eviction. Only user movement
// changes the paging direction, never the scroll used to restore an anchor.
let previousY = 0
let direction = null
function prefetch() {
    if (!online) return
    const remaining = document.documentElement.scrollHeight - innerHeight - scrollY
    const edge = direction === 'older' && !pinned && hasOlder && scrollY < 2 * innerHeight ? 'older'
        : direction === 'newer' && hasNewer && remaining < 2 * innerHeight ? 'newer' : null
    if (edge && edge !== pageEdge) post(edge)
    pageEdge = edge
}
window.addEventListener('scroll', () => {
    const remaining = document.documentElement.scrollHeight - scrollY - innerHeight
    if (following && scrollY !== previousY && (pinned ? remaining > 48 : lastAnchor)) {
        requestAnimationFrame(() => { if (following) restore(lastAnchor) })
        return
    }
    if (scrollY === previousY) return
    direction = scrollY < previousY ? 'older' : 'newer'
    previousY = scrollY
    const wasPinned = pinned
    pin(!hasNewer && remaining <= 48)
    if (wasPinned && !pinned) savePosition()
    prefetch()
    if (!pinned && !positionTimer) positionTimer = setTimeout(savePosition, 120)
}, {passive:true})

function anchor() {
    if (pinned) return null
    // Search vertically so the anchor also works beside a short bubble or in a gap.
    let low = 0
    let high = main.children.length
    while (low < high) {
        const middle = Math.floor((low + high) / 2)
        if (main.children[middle].getBoundingClientRect().bottom <= topInset) low = middle + 1
        else high = middle
    }
    const node = main.children[low]
    return node && {node, y:node.getBoundingClientRect().top}
}
let lastAnchor, positionTimer, pageEdge
function savePosition() {
    clearTimeout(positionTimer)
    positionTimer = null
    lastAnchor = anchor()
    if (lastAnchor) post('position', {pinned, id:lastAnchor.node.dataset.id, y:lastAnchor.y})
}
window.addEventListener('pagehide', () => { if (positionTimer) savePosition() })
function restore(position) {
    if (pinned) window.scrollTo(0,document.body.scrollHeight)
    else if (position?.node.isConnected) window.scrollBy(0,position.node.getBoundingClientRect().top-position.y)
    previousY = scrollY
    lastAnchor = anchor()
}
window.addEventListener('resize', () => restore(lastAnchor))
document.fonts.addEventListener('loadingdone', () => restore(lastAnchor))
main.addEventListener('toggle', event => {
    if (event.target.tagName === 'DETAILS' && !pinned) lastAnchor = anchor()
},true)
window.transcript = {
    apply(packet) {
        let position = following && lastAnchor ? lastAnchor : anchor()
        if (packet.reset || packet.order || packet.remove?.length || packet.entries?.length) pageEdge = null
        if (packet.reset || packet.scrollToBottom) direction = null
        if (packet.reset) {
            waitingImages.clear()
            mediaObserver.disconnect()
            codeObserver.disconnect()
            main.replaceChildren()
            rows.clear()
            pin(true)
        }
        if (packet.topInset !== undefined) {
            topInset = packet.topInset
            document.body.style.paddingTop = topInset + 'px'
        }
        if (packet.bottomInset !== undefined) document.body.style.paddingBottom = packet.bottomInset + 'px'
        if (packet.dark !== undefined) document.documentElement.classList.toggle('dark', packet.dark)
        if (packet.mobile !== undefined) document.documentElement.classList.toggle('mobile', packet.mobile)
        if (packet.phone !== undefined) document.documentElement.classList.toggle('phone', packet.phone)
        if (packet.scale) document.documentElement.style.fontSize = 15*packet.scale+'px'
        const onlineChanged = packet.online !== undefined && online !== packet.online
        if (onlineChanged) {
            online = packet.online
            if (online) loadImages()
        }
        // A run's ID follows its first step. Keep the DOM anchor across page boundaries.
        const removedSteps = new Map()
        for (const id of packet.remove || []) {
            const row = rows.get(id)
            for (const step of row?.stepIDs || []) removedSteps.set(step, row)
            if (row) release(row)
            rows.delete(id)
            if (!row?.stepIDs) row?.remove()
        }
        if (removedSteps.size) {
            const detached = new Set(removedSteps.values())
            for (const entry of packet.entries || []) {
                if (!entry.steps || rows.has(entry.id)) continue
                const match = entry.steps.find(step => removedSteps.has(step.id))
                if (!match) continue
                const row = removedSteps.get(match.id)
                if (!detached.delete(row)) continue
                row.dataset.id = entry.id
                rows.set(entry.id, row)
            }
            for (const row of detached) row.remove()
        }
        for (const entry of packet.entries || []) render(entry, packet.order)
        if (packet.order) {
            let next = main.firstChild
            for (const id of packet.order) {
                const row = rows.get(id)
                if (row !== next) main.insertBefore(row,next)
                next = row.nextSibling
            }
        }
        if (onlineChanged || (!online && packet.entries?.length)) {
            for (const control of main.querySelectorAll('.activity button')) control.disabled = !online
        }
        if (packet.state) {
            statusLine.textContent = online ? ({running:'Working…', waitingApproval:'Waiting for approval',
                crashed:'Session interrupted'}[packet.state] || '') : ''
        }
        if (packet.hasOlder !== undefined) hasOlder = packet.hasOlder
        if (packet.hasNewer !== undefined) hasNewer = packet.hasNewer
        if (!hasOlder || !online) olderButton.remove()
        else if (!olderButton.isConnected) main.before(olderButton)
        if (!hasNewer || !online) newerButton.remove()
        else if (!newerButton.isConnected) main.after(newerButton)
        if (packet.anchor && rows.has(packet.anchor)) {
            pin(false)
            position = {node:rows.get(packet.anchor), y:packet.offset}
        }
        if (packet.scrollToBottom) pin(true)
        if (packet.reset || packet.scrollToBottom) following = !!packet.mobile
        restore(position)
        // A short page (often one collapsed tool run) cannot produce a scroll event.
        if (online && pinned && hasOlder && !hasNewer && main.childElementCount &&
            document.documentElement.scrollHeight < innerHeight + 180) {
            if (pageEdge !== 'older') post('older')
            pageEdge = 'older'
        } else {
            // A page of tools can extend the existing run without moving any pixels.
            prefetch()
        }
    }
}
post('ready')
