// Build from the pinned packages in apple/Tests/README.md, outside the app.
import {mathjax} from '@mathjax/src/mjs/mathjax.js'
import {browserAdaptor} from '@mathjax/src/mjs/adaptors/browserAdaptor.js'
import {RegisterHTMLHandler} from '@mathjax/src/mjs/handlers/html.js'
import {TeX} from '@mathjax/src/mjs/input/tex.js'
import {SVG} from '@mathjax/src/mjs/output/svg.js'
import '@mathjax/src/mjs/input/tex/ams/AmsConfiguration.js'
import '@mathjax/src/mjs/input/tex/boldsymbol/BoldsymbolConfiguration.js'
import '@mathjax/src/mjs/input/tex/physics/PhysicsConfiguration.js'

// esbuild resolves this glob at build time. A glyph lookup never fetches a URL.
mathjax.asyncIsSynchronous = true
mathjax.asyncLoad = path => {
    const name = path.split('/').pop().replace(/\.js$/, '')
    return require('./node_modules/@mathjax/mathjax-newcm-font/mjs/svg/dynamic/' + name + '.js')
}
RegisterHTMLHandler(browserAdaptor())
const input = new TeX({
    packages:['base', 'ams', 'boldsymbol', 'physics'],
    formatError: (_, error) => { throw error }
})
const output = new SVG({fontCache:'none', linebreaks:{inline:false}})
const equations = mathjax.document(document, {InputJax:input, OutputJax:output})

export function typeset(tex, display) {
    // Physics matrix generators allocate their rows before TeX checks maxBuffer.
    const generator = /\\(?:imat|identitymatrix|xmat|xmatrix|zmat|zeromatrix)\b/
    if (tex.length > 5120 || (generator.test(tex) && /\d{3}/.test(tex))) {
        throw new Error('Formula exceeds the rendering limit')
    }
    input.reset()
    return equations.convert(tex, {display})
}
