// Opens a page in Chromium, Firefox and WebKit with the Playwright that
// setup.sh installs globally, and checks that each browser runs the page's
// script. tests/setup-script-test.sh runs it as the user that setup.sh has
// set up.
//
// Usage: node open-a-page-in-each-playwright-browser.js
//
// Node.js looks for a global package only in the directories that NODE_PATH
// names. setup.sh sets that variable for the user, so the script has to run
// in a login shell of that user. The page is given to the browser as text,
// so the check needs no network. Exits 0 when every browser passes, 1
// otherwise.

const { chromium, firefox, webkit } = require('@playwright/test');

const PAGE = `<p id="product"></p>
<script>document.getElementById('product').textContent = String(6 * 7);</script>`;

async function openPage(browserType) {
    const browser = await browserType.launch();
    try {
        const page = await browser.newPage();
        await page.setContent(PAGE);
        const text = await page.textContent('#product');
        if (text !== '42') {
            throw new Error(`the page's script wrote "${text}" and not "42"`);
        }
    } finally {
        await browser.close();
    }
}

(async () => {
    let failures = 0;
    for (const [name, browserType] of Object.entries({ chromium, firefox, webkit })) {
        try {
            await openPage(browserType);
            console.log(`ok    ${name} opens a page and runs its script`);
        } catch (error) {
            failures += 1;
            console.log(`FAIL  ${name} opens a page and runs its script`);
            console.log(`      ${String(error.message).split('\n').join('\n      ')}`);
        }
    }
    process.exit(failures === 0 ? 0 : 1);
})();
