'use strict'
function applyAppearance(size) {
    const theme = matchMedia('(prefers-color-scheme: dark)')
    const applyTheme = () => document.documentElement.classList.toggle('dark', theme.matches)
    applyTheme()
    theme.onchange = applyTheme
    document.documentElement.style.fontSize = size + 'px'
}

function showSource(text, extension, line, size = 16) {
    applyAppearance(size)
    const code = document.querySelector('code')
    const aliases = {rs:'rust', h:'c', m:'c', mm:'cpp', hpp:'cpp', zsh:'bash', sh:'bash', py:'python'}
    const language = Object.hasOwn(aliases, extension) ? aliases[extension] : extension
    if (language && hljs.getLanguage(language) && text.length < 80000) {
        code.innerHTML = hljs.highlight(text, {language}).value
    } else {
        code.textContent = text
    }
    const numbers = document.querySelector('#numbers')
    const rows = Array.from({length:text.split('\n').length}, (_,i)=>i+1)
    if (line > 0 && line <= rows.length) {
        // Bind the marker to the actual row. WebKit can round fractional line heights.
        const target = document.createElement('span')
        target.id = 'target'
        target.textContent = line
        const before = line > 1 ? rows.slice(0, line - 1).join('\n') + '\n' : ''
        const after = line < rows.length ? '\n' + rows.slice(line).join('\n') : ''
        numbers.replaceChildren(before, target, after)
        target.scrollIntoView({block:'center', inline:'nearest'})
    } else {
        numbers.textContent = rows.join('\n')
    }
}

function showMarkdown(text, size = 16, phone = false) {
    applyAppearance(size)
    document.documentElement.classList.toggle('phone', phone)
    const markdown = window.markdownit({html:false, linkify:true})
    const typeset = markdownMath(markdown)
    markdown.linkify.set({fuzzyLink:false, fuzzyEmail:false})
    // A report cannot grant access to new files or load external images.
    markdown.renderer.rules.image = (tokens, i) => markdown.utils.escapeHtml(tokens[i].content)
    const article = document.createElement('article')
    article.innerHTML = markdown.render(text)
    for (const table of article.querySelectorAll('table')) {
        const wrapper = document.createElement('div')
        wrapper.className = 'table'
        table.replaceWith(wrapper)
        wrapper.append(table)
    }
    for (const code of article.querySelectorAll('pre > code')) {
        const language = code.className.replace(/^language-/, '')
        if (language && hljs.getLanguage(language) && code.textContent.length < 80000) {
            code.innerHTML = hljs.highlight(code.textContent, {language}).value
        }
    }
    for (const link of article.querySelectorAll('a')) {
        const path = link.getAttribute('href')
        if (/^https?:\/\//i.test(path)) continue
        const label = document.createElement('button')
        label.className = 'attachment'
        label.type = 'button'
        label.title = path
        if (!link.childElementCount && link.textContent.includes('/')) {
            const parts = link.textContent.split('/')
            label.append(parts.shift())
            for (const part of parts) label.append('/', document.createElement('wbr'), part)
        } else {
            label.append(...link.childNodes)
        }
        const destination = document.createElement('span')
        destination.className = 'destination'
        destination.textContent = path
        destination.hidden = true
        label.setAttribute('aria-expanded','false')
        label.onclick = () => {
            destination.hidden = !destination.hidden
            label.setAttribute('aria-expanded', String(!destination.hidden))
        }
        link.replaceWith(label, destination)
    }
    document.body.className = 'report'
    document.body.replaceChildren(article)
    typeset(article)
}
