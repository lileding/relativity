'use strict'

// Only the assistant transcript opts in. Markdown reports and user input remain inert.
function codexDirectives(markdown) {
    const labels = new Map(Object.entries({
        'browser-complete':'Browser', 'created-thread':'Created thread',
        'inbox-item':'Inbox', 'archive-thread':'Archive thread', 'thread-purpose-changed':'Thread purpose',
        'git-stage':'Git stage', 'git-commit':'Git commit', 'git-create-branch':'Git branch',
        'git-push':'Git push', 'git-create-pr':'Pull request', 'pr-auto-fix-progress':'PR fixes',
        'automation-update':'Automation', 'automation-citation':'Automation', 'scheduled-task-receipt':'Scheduled task',
        'artifact-template':'Template', 'codex-realtime-inline':'Voice', 'code-comment':'Review',
        'codex-inline-vis':'Visualization', 'codex-file-citation':'File'
    }))

    // Parse one directive at a token boundary. JSON strings may contain braces or escaped quotes.
    function parse(source, pos) {
        const start = /:{1,3}([a-z][\w-]*)\{/y
        start.lastIndex = pos
        const header = start.exec(source)
        if (!header) return null
        const attrs = Object.create(null)
        const field = /([\w-]+)=("(?:[^"\\\r\n]|\\[^\r\n])*"|[^\s"{}]+)/y
        let index = start.lastIndex
        while (index < source.length) {
            while (source[index] === ' ' || source[index] === '\t') index++
            if (source[index] === '}') return {name:header[1], attrs, end:index + 1}
            field.lastIndex = index
            const match = field.exec(source)
            if (!match || match[1] in attrs) return null
            const value = match[2]
            if (value.startsWith('"')) {
                try { attrs[match[1]] = JSON.parse(value) } catch { return null }
            } else {
                if (['path','file'].includes(match[1])) return null
                attrs[match[1]] = value
            }
            index = field.lastIndex
            if (!/[ \t}]/.test(source[index])) return null
        }
        return null
    }

    markdown.inline.ruler.before('escape', 'codex', (state, silent) => {
        const {src, pos, posMax, env} = state
        if (!env.directives || state.linkLevel || src[pos] !== ':' || src[pos-1] === ':' || src.startsWith(':::',pos)) return false
        const directive = parse(src, pos)
        if (!directive) {
            // A path may arrive across several deltas. Never publish a partial attachment.
            if (!/^:{1,2}(?:codex-file-citation|code-comment|codex-inline-vis)\{[^\n}]*$/.test(src.slice(pos,posMax))) return false
            if (!silent) state.pending += '…'
            state.pos = posMax
            return true
        }
        if (directive.end > posMax || !labels.has(directive.name)) return false
        const {name, attrs} = directive
        const path = name === 'codex-file-citation' ? attrs.path :
            name === 'code-comment' || name === 'codex-inline-vis' ? attrs.file : null
        if ((name === 'codex-file-citation' || name === 'codex-inline-vis') && !path) return false
        if (name !== 'codex-file-citation' && path && !src.startsWith('::',pos)) return false
        if (path && !validAttachment(path) && !/^https?:\/\/[^\s]+$/i.test(path)) return false
        if (!silent) state.push('codex', '', 0).meta = {...directive, pos, path, label:labels.get(name)}
        state.pos = directive.end
        return true
    })

    function placeholder(env, directive) {
        const index = env.directives.push(directive) - 1
        return '<span data-directive="' + index + '"></span>'
    }
    markdown.renderer.rules.codex = (tokens, i, options, env) => placeholder(env, tokens[i].meta)
    const text = markdown.renderer.rules.text
    markdown.renderer.rules.text = (tokens, i, options, env, renderer) => {
        const html = text(tokens, i, options, env, renderer)
        if (!env.directives) return html
        if (html.includes('\ue200')) {
            // Some historical results include an opaque ID but no source URL.
            return html.replace(/\ue200(?:cite|filecite)((?:\ue202turn\d+[a-z]+\d+)+)\ue201/g, (_, refs) =>
                refs.slice(1).split('\ue202').map(id => {
                    const ids = env.citationIDs ??= new Map()
                    if (!ids.has(id)) ids.set(id, ids.size + 1)
                    const kind = id.includes('file') ? 'File' : 'Source'
                    return '<span class="citation" title="' + id + '">' + kind + ' ' + ids.get(id) + '</span>'
                }).join(' '))
        }
        if (!tokens[i].content.includes('【F:')) return html
        const escape = markdown.utils.escapeHtml
        const content = tokens[i].content
        let output = '', last = 0
        for (const match of content.matchAll(/【F:([^\n】]+?)†L([1-9]\d*)(?:-L([1-9]\d*))?】/g)) {
            const [,path,start,end] = match
            if (!validAttachment(path)) continue
            output += escape(content.slice(last, match.index)) + placeholder(env, {
                name:'codex-file-citation', path, attrs:{start,end}
            })
            last = match.index + match[0].length
        }
        return output + escape(content.slice(last))
    }

    markdown.block.ruler.before('fence', 'codex', (state, start, end, silent) => {
        if (!state.env.directives || state.sCount[start] - state.blkIndent >= 4) return false
        const line = i => state.src.slice(state.bMarks[i]+state.tShift[i],state.eMarks[i]).trimEnd()
        const first = line(start)
        const memory = first === '<oai-mem-citation>'
        const plan = first === '<proposed_plan>'
        const header = first.startsWith(':::') && parse(first,0)
        if (!memory && !plan && (!header || header.end !== first.length ||
            !['github-details','writing','task-stub'].includes(header.name))) return false
        const close = memory ? '</oai-mem-citation>' : plan ? '</proposed_plan>' : ':::'
        let stop = start + 1
        while (stop < end && line(stop) !== close) stop++
        if (stop === end) return false
        if (silent) return true
        if (memory) {
            const entries = state.getLines(start+1,stop,state.blkIndent,false)
            const token = state.push('codex', '', 0)
            token.map = [start,stop + 1]
            token.meta = {name:'memory', entries}
        } else {
            const {name,attrs} = plan ? {name:'plan',attrs:{title:'Proposed plan'}} : header
            const details = state.push('details_open','details',1)
            details.map = [start,stop+1]
            if (attrs.open === 'true' || name !== 'github-details') details.attrSet('open','')
            state.push('summary_open','summary',1)
            state.push('text','',0).content = attrs.summary || attrs.title || (name === 'task-stub' ? 'Task' : 'Draft')
            state.push('summary_close','summary',-1)
            const max = state.lineMax
            state.lineMax = stop
            state.md.block.tokenize(state,start+1,stop)
            state.lineMax = max
            state.push('details_close','details',-1)
        }
        state.line = stop + 1
        return true
    }, {alt:['paragraph']})
}

// Directives describe past results. Only an explicit click can open a file or a web link.
function showCodexResults(row, id, directives) {
    const outputs = new Map()
    for (const slot of row.querySelectorAll('[data-directive]')) {
        const {name,attrs,path,label,entries} = directives[slot.dataset.directive]
        if (name === 'memory') {
            const details = element('details')
            details.className = 'references'
            details.append(element('summary','Memory references'))
            const citations = entries.match(/<citation_entries>([\s\S]*?)<\/citation_entries>/)?.[1] || ''
            for (const line of citations.trim().split('\n')) {
                if (line.trim()) details.append(element('div',line.replace(/\|note=\[(.*)\]$/, ' · $1')))
            }
            slot.replaceWith(details)
            continue
        }
        const parent = slot.parentElement
        let link
        if (path) {
            const file = path.split('/').pop()
            const start = Number(attrs.line_range_start ?? attrs.lineRangeStart ?? attrs.start)
            const end = Number(attrs.line_range_end ?? attrs.lineRangeEnd ?? attrs.end)
            const target = {id,path}
            if (Number.isSafeInteger(start) && start > 0) target.line = start
            const suffix = target.line ? ':' + start + (Number.isSafeInteger(end) && end > start ? '–' + end : '') : ''
            const external = /^https?:\/\//i.test(path)
            const open = external ? () => post('openLink',{url:path}) : () => post('preview',target)
            if (name === 'codex-file-citation' && attrs.purpose === 'output' && !external) {
                if (!outputs.has(path)) outputs.set(path, outputFile(file, path, open))
                slot.remove()
                if (parent.tagName === 'P' && !parent.children.length && !parent.textContent.trim()) parent.remove()
                continue
            }
            link = button((attrs.label || file) + suffix,open)
            link.className = 'attachment'
            if (name !== 'code-comment') {
                slot.replaceWith(link)
                continue
            }
        }
        slot.className = 'notice'
        slot.append(element('strong',attrs.title || attrs.name || label))
        if (link) slot.append(' ',link)
        const detail = attrs.body || attrs.summary || attrs.message || attrs.reason || attrs.prompt ||
            attrs.branch || attrs.hash || attrs.commit || attrs.status || attrs.purpose || attrs.threadId || attrs.clientThreadId || attrs.id
        if (detail) slot.append(element('span',detail))
        if (/^https?:\/\/[^\s]+$/i.test(attrs.url)) {
            const url = button('Open',() => post('openLink',{url:attrs.url}))
            url.className = 'attachment'
            slot.append(' ', url)
        }
    }
    if (outputs.size) {
        const card = element('div')
        card.className = 'outputs'
        card.append(...outputs.values())
        row.append(card)
    }
}

function outputFile(file, path, open) {
    const item = element('div')
    item.className = 'output'
    const control = button('',open)
    control.setAttribute('aria-label','Open ' + file)
    const type = file.match(/\.([a-z0-9]{1,5})$/i)?.[1].toUpperCase() || 'FILE'
    const icon = element('span',type)
    icon.className = 'file-icon'
    icon.setAttribute('aria-hidden','true')
    if (type === 'PDF') icon.classList.add('pdf')
    control.append(icon, element('span',file), element('span','Open'))
    const menu = element('div')
    menu.hidden = true
    const toggle = iconButton('More actions for ' + file, 'M6 9L12 15L18 9', () => {
        menu.hidden = !menu.hidden
        toggle.setAttribute('aria-expanded',String(!menu.hidden))
    })
    toggle.setAttribute('aria-expanded','false')
    for (const [label,text] of [['Copy filename',file],['Copy path',path]]) {
        menu.append(button(label, () => {
            post('copyCode',{text})
            toggle.click()
        }))
    }
    item.append(control,toggle,menu)
    return item
}

// Preserve Markdown, TeX and literal examples when copying a reply with citations.
// Inline offsets are relative to a paragraph, which Markdown may have de-indented.
function copyCodexReply(markdown, source) {
    const lines = source.split(/\r\n?|\n/)
    for (const block of markdown.parse(source,{directives:[]}).reverse()) {
        if (!block.map) continue
        const [start, end] = block.map
        if (block.meta?.name === 'memory') {
            lines.splice(start,end-start)
            continue
        }
        if (block.type === 'details_open') {
            lines[end-1] = ''
            lines[start] = lines[start].match(/(?:title|summary)="([^"]+)"/)?.[1] || ''
            continue
        }
        if (block.type !== 'inline') continue
        for (const token of block.children.slice().reverse()) {
            if (token.type !== 'codex') continue
            const {pos, end:limit, attrs, path, label} = token.meta
            const prefix = block.content.slice(0,pos).split('\n')
            const index = start + prefix.length - 1
            const column = prefix.at(-1).length
            const raw = block.content.slice(pos,limit)
            const line = lines[index]
            const offset = line?.indexOf(prefix.at(-1) + raw) ?? -1
            if (offset < 0) continue
            const value = [attrs.title || attrs.name, attrs.label || path?.split('/').pop(),
                attrs.body || attrs.summary || attrs.message || attrs.url].filter(Boolean).join(' · ') || label
            lines[index] = line.slice(0,offset+column) + value + line.slice(offset+column+raw.length)
        }
    }
    return lines.join('\n').trimEnd()
}
