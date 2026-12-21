// Syntax colours for the text preview, with highlight.js. The core is small;
// each language loads the first time a file of it is shown.
import hljs from "https://esm.sh/highlight.js@11.11.1/lib/core?target=es2022";

const LANGUAGE_URL = name => `https://esm.sh/highlight.js@11.11.1/lib/languages/${name}?target=es2022`;
const loading = new Map();

function language(name) {
    if (hljs.getLanguage(name)) return Promise.resolve();
    if (!loading.has(name))
        loading.set(name, import(LANGUAGE_URL(name)).then(mod => hljs.registerLanguage(name, mod.default)));
    return loading.get(name);
}

// Colour the code in `node` (a <code>) as `name`.
export async function highlight(node, name) {
    await language(name);
    hljs.highlightElement(node);
}
