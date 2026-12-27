// Runs in the pages people turned Adaptive Dark Mode on for, out of the page's reach. Says if the page should be left
// alone: it's dark by itself, or it says it supports dark, or only light. The colors in here are the page's own, also
// while it's darkened.
(send, onStop) => {
    const color = document.createElement('canvas').getContext('2d', { willReadFrequently: true });
    color.canvas.width = color.canvas.height = 1;
    const known = new Map();
    const read = (text) => {
        if (known.has(text)) return known.get(text);
        color.clearRect(0, 0, 1, 1);
        color.fillStyle = text;
        color.fillRect(0, 0, 1, 1);
        const [r, g, b, a] = color.getImageData(0, 0, 1, 1).data;
        const isDark = a < 128 ? null : 0.2126 * r + 0.7152 * g + 0.0722 * b < 100;
        known.set(text, isDark);
        return isDark;
    };
    // Null if it has no color.
    const isDark = (element) => read(getComputedStyle(element).backgroundColor);
    const says = () => {
        const words = `${getComputedStyle(document.documentElement).colorScheme} ${document.querySelector('meta[name="color-scheme" i]')?.content}`;
        return /\b(dark|only)\b/i.test(words);
    };
    // Its background, or if that's light, most of what's on it.
    const looksDark = () => {
        if (isDark(document.documentElement) ?? isDark(document.body)) return true;
        let dark = 0;
        for (let x = 1; x < 6; x++) for (let y = 1; y < 6; y++) {
            for (const element of document.elementsFromPoint(innerWidth * x / 6, innerHeight * y / 6)) {
                const here = isDark(element);
                if (here === null) continue;
                if (here) dark++;
                break;
            }
        }
        return dark > 19;
    };
    let last, waiting;
    const look = () => {
        waiting = null;
        if (!document.body) return;
        const now = says() || looksDark() ? 'own' : 'light';
        if (now !== last) send(last = now);
    };
    const soon = () => { waiting ??= setTimeout(look, 100); };
    // Sites with a switch of their own mostly change one of these.
    const watcher = new MutationObserver(soon);
    const start = () => {
        look();
        for (const element of [document.documentElement, document.body]) if (element) watcher.observe(element, { attributes: true });
    };
    if (document.readyState === 'loading') addEventListener('DOMContentLoaded', start, { once: true });
    else start();
    addEventListener('load', soon);
    onStop(() => { watcher.disconnect(); clearTimeout(waiting); removeEventListener('load', soon); removeEventListener('DOMContentLoaded', start); });
}
