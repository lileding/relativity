'use strict'
function showSource(text, extension, line, size = 16) {
    const theme = matchMedia('(prefers-color-scheme: dark)')
    const applyTheme = () => document.documentElement.classList.toggle('dark', theme.matches)
    applyTheme()
    theme.onchange = applyTheme
    document.documentElement.style.fontSize = size + 'px'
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
