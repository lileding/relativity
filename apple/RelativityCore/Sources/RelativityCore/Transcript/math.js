'use strict'

// Native copy reads the original TeX. Highlight the visible formula as a unit,
// independently of how the source text wraps inside its selection layer.
document.addEventListener('selectionchange', () => {
    const selection = document.getSelection()
    for (const node of document.querySelectorAll('.math.selected')) node.classList.remove('selected')
    if (!selection || selection.isCollapsed) return
    const range = selection.getRangeAt(0)
    const root = range.commonAncestorContainer
    const formula = root.parentElement?.closest('.math')
    if (formula) {
        formula.classList.add('selected')
        return
    }
    if (root.nodeType === Node.TEXT_NODE) return
    for (const source of root.querySelectorAll('.math-source')) {
        if (range.intersectsNode(source)) source.closest('.math').classList.add('selected')
    }
})

// Consume TeX before Markdown can unescape its delimiters or format subscripts.
function markdownMath(markdown, beforeLayout) {
    // Protect standalone environments from list markers and paragraph breaks.
    markdown.block.ruler.before('fence', 'math', (state, start, end, silent) => {
        const line = index => state.src.slice(state.bMarks[index] + state.tShift[index], state.eMarks[index]).trimEnd()
        const open = line(start)
        if (open !== '\\[' && open !== '$$') return false
        const close = open === '$$' ? '$$' : '\\]'
        for (let index = start + 1; index < end; index++) {
            if (state.eMarks[index] - state.bMarks[start] > 5124) return false
            if (line(index) !== close) continue
            if (silent) return true
            const token = state.push('math', '', 0)
            state.line = index + 1
            token.map = [start, state.line]
            token.content = state.getLines(start, state.line, state.blkIndent, false).trim()
            return true
        }
        return false
    }, {alt:['paragraph']})

    markdown.inline.ruler.before('escape', 'math', (state, silent) => {
        const {src, pos, posMax} = state
        const pair = src.slice(pos, pos + 2)
        const close = pair === '\\(' ? '\\)' : pair === '\\[' ? '\\]' :
            pair === '$$' ? '$$' : src[pos] === '$' ? '$' : null
        if (!close || (close === '$' && /\s/.test(src[pos + 1]))) return false
        const start = pos + close.length
        for (let end = start; end < posMax && end - start <= 5120; end++) {
            if (src.startsWith(close, end) && end + close.length <= posMax) {
                if (end === start || (close === '$' &&
                    (/\s/.test(src[end - 1]) || /\d/.test(src[end + 1])))) return false
                if (!silent) {
                    const token = state.push('math', '', 0)
                    token.content = src.slice(pos, end + close.length)
                }
                state.pos = end + close.length
                return true
            }
            if (src[end] === '\\') end++
        }
        // Leave an incomplete delimiter visible while the answer is streaming.
        if (close !== '$') {
            if (!silent) state.pending += pair
            state.pos += 2
            return true
        }
        return false
    })
    markdown.renderer.rules.math = (tokens, index) => {
        const raw = tokens[index].content
        const display = raw.startsWith('\\[') || raw.startsWith('$$')
        return '<span class="math' + (display ? ' display' : '') + '">' +
            markdown.utils.escapeHtml(raw) + '</span>'
    }

    let loading = false
    const pending = new Set()
    function drain() {
        const restore = beforeLayout?.()
        const start = performance.now()
        for (const node of pending) {
            pending.delete(node)
            if (!node.isConnected) continue
            const raw = node.textContent
            const delimiter = raw.startsWith('$') && !raw.startsWith('$$') ? 1 : 2
            const tex = raw.slice(delimiter, -delimiter)
            try {
                const result = RelativityMath.typeset(tex, node.classList.contains('display'))
                // The scroll container establishes the inline baseline. Leave
                // selectable source text over the paths for native text copy.
                const svg = result.querySelector('svg')
                result.style.verticalAlign = svg.style.verticalAlign
                svg.setAttribute('aria-hidden', 'true')
                const source = document.createElement('span')
                source.className = 'math-source'
                source.textContent = raw
                result.append(source)
                node.replaceChildren(result)
            } catch (error) {
                // Keep the original TeX visible on unsupported or malformed input.
                node.title = String(error.message || error)
            }
            if (performance.now() - start >= 8) break
        }
        restore?.()
        if (pending.size) setTimeout(drain, 0)
    }

    return (container, previous = []) => {
        const idle = !pending.size
        container.querySelectorAll('.math').forEach((node, index) => {
            const old = previous[index]
            if (old?.querySelector('.math-source')?.textContent === node.textContent) node.replaceWith(old)
            else pending.add(node)
        })
        if (!idle || !pending.size) return
        if (window.RelativityMath) {
            setTimeout(drain, 0)
        } else if (!loading) {
            loading = true
            const script = document.createElement('script')
            script.src = 'mathjax.min.js'
            script.onload = drain
            script.onerror = () => {
                pending.clear()
                loading = false
                console.error('Could not load the local math renderer')
            }
            document.head.append(script)
        }
    }
}
