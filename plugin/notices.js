#!/usr/bin/env node
// Makes the short videos shown when someone plays a programme from the channel.
// Needs Playwright and ffmpeg.
const { chromium } = require('playwright');
const { execFileSync } = require('child_process');
const fs = require('fs');
const os = require('os');
const path = require('path');

const heart = '<svg viewBox="0 0 24 24"><path d="M12 21 3.6 12.6a5.6 5.6 0 0 1 8-7.9l.4.4.4-.4a5.6 5.6 0 0 1 8 7.9z"/></svg>';
const notices = {
    'not-requested': ['This programme hasn’t been downloaded yet', [
        'Go back to the programme',
        `Add it to your favourites with the heart ${heart}`,
        'Watch it in your library once it has downloaded',
    ]],
    'on-its-way': ['This programme is on its way', [
        'It has been requested and will download soon',
        'Look for it in your library a little later',
    ]],
    failed: ['This programme hasn’t downloaded yet', [
        'The last attempt didn’t work',
        'It will be tried again automatically every hour',
        'If it still isn’t in your library tomorrow, tell whoever runs this server',
    ]],
    downloaded: ['This programme has been downloaded', [
        'Go to your library and search for it there',
        'If you can’t find it, tell whoever runs this server',
    ]],
    unavailable: ['Downloads can’t be checked right now', [
        'Try again in a few minutes',
        'If this keeps happening, tell whoever runs this server',
    ]],
};

const page = (title, lines, steps) => `<!DOCTYPE html><meta charset="utf-8"><style>
    body { margin: 0; width: 1280px; height: 720px; box-sizing: border-box; padding: 0 130px;
        display: flex; flex-direction: column; justify-content: center;
        background: #101418; color: #fff; font-family: Inter, "DejaVu Sans", sans-serif; }
    h1 { margin: 0 0 44px; font-size: 52px; line-height: 1.2; font-weight: 700; text-wrap: balance; }
    ol { margin: 0; padding: 0; list-style: none; counter-reset: n; }
    li { counter-increment: n; display: flex; align-items: center; margin: 0 0 26px; font-size: 34px; line-height: 1.35; }
    ol.steps li::before { content: counter(n); flex: none; width: 56px; height: 56px; margin-right: 26px; border-radius: 50%;
        background: #00a4dc; color: #fff; font-weight: 700; font-size: 28px; line-height: 56px; text-align: center; }
    svg { width: 38px; height: 38px; fill: #f2445c; vertical-align: -7px; }
</style><h1>${title}</h1><ol class="${steps ? 'steps' : ''}">${lines.map((line) => `<li><span>${line}</span></li>`).join('')}</ol>`;

(async () => {
    const out = path.join(__dirname, 'Jellyfin.Plugin.GetIplayer', 'notices');
    const work = fs.mkdtempSync(path.join(os.tmpdir(), 'notices-'));
    const browser = await chromium.launch();
    const tab = await browser.newPage({ viewport: { width: 1280, height: 720 } });
    for (const [name, [title, lines]] of Object.entries(notices)) {
        const image = path.join(work, `${name}.png`);
        await tab.setContent(page(title, lines, name === 'not-requested'));
        await tab.screenshot({ path: image });
        // Plain H.264 and AAC, so that every client can play it without converting.
        execFileSync('ffmpeg', ['-v', 'error', '-y', '-loop', '1', '-framerate', '25', '-i', image,
            '-f', 'lavfi', '-i', 'anullsrc=r=48000:cl=stereo', '-t', '15',
            '-c:v', 'libx264', '-profile:v', 'main', '-level', '3.1', '-pix_fmt', 'yuv420p', '-tune', 'stillimage',
            '-crf', '26', '-g', '250', '-c:a', 'aac', '-b:a', '64k', '-movflags', '+faststart', path.join(out, `${name}.mp4`)]);
    }
    await browser.close();
    fs.rmSync(work, { recursive: true });
})();
