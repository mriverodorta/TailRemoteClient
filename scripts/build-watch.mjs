// Run node scripts/build-watch.mjs after changing the videos or shared navigation.
// Commit the static output with the source. Pages needs no build dependencies.
import {readFileSync, writeFileSync, mkdirSync, readdirSync} from 'node:fs';
import {fileURLToPath} from 'node:url';
import assert from 'node:assert/strict';

process.chdir(fileURLToPath(new URL('../site/', import.meta.url)));
const check = process.argv.includes('--check');
const read = path => readFileSync(path, 'utf8');
function output(path, value) {
  if (check) assert.ok(read(path) === value, 'Regenerate ' + path);
  else writeFileSync(path, value);
}

const home = 'https://tailrove.com';
const repository = 'https://github.com/mriverodorta/TailRove';
const media = 'https://media.tailrove.com/web/videos';
// Original publication of this series. Keep the first publication date across the domain move.
const published = '2026-12-25T19:11:56Z';
const page = read('index.html');
for (const file of ['index.html', 'llms.txt', 'SKILL.md']) {
  const contents = read(file);
  assert(contents.includes(repository + '/'), 'Check the release repository in ' + file);
  assert(!/mriverodorta\/TailRemoteClient|tailremoteclient\.com/i.test(contents), 'Legacy link in ' + file);
}
const manifest = file => JSON.parse(read(file).replace(/^window\.\w+\s*=\s*/, '').trim().replace(/;$/, ''));
const timing = {pitch:manifest('video/pitch-timing.js'), ...manifest('video/tutorials.js')};
const guides = new Map([...page.matchAll(/<article id="([^"]+)" data-films="([^"]+)">/g)]
  .map(([,anchor,id]) => [id,anchor]));

const catalog = [
  ['pitch','product-tour','TailRove product tour','Connect to another Mac, add a second desktop, send keyboard shortcuts and bring remote audio to your speakers.'],
  ['discover','discover-a-mac','Discover and save a Mac','Find Macs running TailRemote Server on your LAN or Tailscale network. Save a computer so you can connect again from the sidebar.'],
  ['quick','quick-connect','Connect to a Mac by address','Use Quick Connect to open a remote Mac by name or Tailscale HTTPS address without saving it first.'],
  ['pair','lan-pairing','Pair a Mac on a trusted LAN','Pair a saved Mac with its Direct Network passcode, then switch to Tailscale when you use a shared network.'],
  ['routes','lan-or-tailscale','Choose LAN or Tailscale','Check which route carries your remote desktop and switch to Tailscale when you leave a trusted network.'],
  ['recovery','reconnect','Recover a dropped connection','Enable automatic reconnection for brief Wi-Fi interruptions and see how to retry if all three attempts fail.'],
  ['wake','wake-on-lan','Wake a Mac over LAN','Learn the network address of a compatible Mac while it’s awake. Then send a wake request on its local network.'],
  ['library','saved-macs','Pin your favorite Macs','Add a saved Mac to Favorites in the sidebar. Open a new viewer window to keep your other Macs within reach.'],
  ['preferences','per-mac-settings','Set preferences for each Mac','Choose playback settings for one saved computer and return to the app defaults without changing your other Macs.'],
  ['keyboard','keyboard-shortcuts','Send shortcuts to a remote Mac','Capture Command-Tab and other keyboard shortcuts in a window or in full screen. Release capture when you need local control.'],
  ['release','pause-keyboard-capture','Pause and resume keyboard capture','Move the pointer outside the viewer to use shortcuts locally, then return to the remote desktop to resume keyboard capture.'],
  ['clipboard','shared-clipboard','Copy and paste between Macs','Choose which way text and links can travel, then use Command-C and Command-V between your Mac and the remote desktop.'],
  ['fit','full-screen','Match your Mac’s screen size','Use borderless full screen and automatic display matching to fit the remote desktop to the monitor in front of you.'],
  ['screens','switch-displays','Switch between remote displays','Select a numbered monitor in Single view and use Control-Command with a number to switch screens from the keyboard.'],
  ['layouts','multiple-monitors','View two remote displays at once','Compare Combined and Separate Windows. Keep both desktops in one window or give each desktop its own full-screen monitor.'],
  ['virtual','virtual-display','Add a virtual display','Give a Mac with one built-in screen a second desktop. See how to view both screens together or on separate monitors.'],
  ['sidecar','ipad-sidecar','Use an iPad as a second display','Extend the remote Mac’s desktop onto an iPad with Sidecar. Use the numbered toolbar controls to switch between both displays.'],
  ['windows','window-management','Resize windows in full screen','Set up window management on the remote Mac so maximized windows fit a virtual display and return to their original size.'],
  ['workspace','keep-virtual-display','Keep a virtual desktop open','Return to a single screen without closing your second desktop. Bring it back with its windows in place during the same session.'],
  ['restore','restore-workspace','Restore your remote workspace','Remember a display layout and restore open windows to a virtual desktop when you reconnect to your Mac.'],
  ['playback','playback-modes','Choose a playback mode','Compare Interactive, Balanced and Smooth playback for typing, working over Wi-Fi and watching video on another Mac.'],
  ['motion','motion-and-detail','Balance motion and detail','Adjust multi-display streaming for smoother motion or sharper text without changing the size of the remote desktops.'],
  ['diagnostics','connection-details','Read connection details','Compare round-trip time and decoded frame rate in the toolbar graphs. Check jitter and packet loss when a video pauses.'],
  ['audio','remote-audio','Listen to a remote Mac','Start and stop remote audio with the speaker button. Use your Mac’s volume keys to control what you hear locally.'],
  ['grab','grab-audio','Play audio only on this Mac','Allow Grab Audio on the remote Mac, silence its speakers during playback and restore the original volume when you finish.'],
  ['updates','app-updates','Update TailRove','Check for updates in TailRove. If you still use TailRemote Client 1.7.2 or earlier, follow the manual upgrade steps.']
].map(([id,slug,title,description]) => {
  const path = '/watch/' + slug + '/';
  const poster = '/video/' + (id === 'pitch' ? 'cover' : id) + '.webp';
  const source = media + '/' + (id === 'virtual' ? 'loop' : id);
  return {id,slug,title,description,path,poster,source,...timing[id]};
});
assert.deepEqual(catalog.map(f => f.id).sort(), Object.keys(timing).sort());
assert.deepEqual(catalog.slice(1).map(f => f.id).sort(), [...guides.keys()].sort());
assert.equal(new Set(catalog.map(f => f.slug)).size, catalog.length);
const escape = s => s.replaceAll('&','&amp;').replaceAll('<','&lt;').replaceAll('>','&gt;').replaceAll('"','&quot;');
const clock = n => Math.floor(n / 60) + ':' + String(Math.floor(n % 60)).padStart(2, '0');
const stamp = n => new Date(Math.round(n * 1000)).toISOString().slice(11,23);
const iso = n => 'PT' + (n >= 60 ? Math.floor(n / 60) + 'M' : '') + (n % 60 ? n % 60 + 'S' : '');

function video(f) {
  return {
    '@type':'VideoObject', '@id':home + f.path + '#video', url:home + f.path,
    name:f.title, description:f.description, about:{'@id':home + '/#app'},
    thumbnailUrl:home + f.poster, contentUrl:f.source + '.mp4',
    uploadDate:published, duration:iso(f.duration), inLanguage:'en'
  };
}

// Shared header and footer use root-relative URLs on the nested watch pages.
const shared = fragment => fragment.replaceAll('href="#','href="/#').replaceAll('href="/#main"', 'href="/"')
  .replaceAll('src="assets/', 'src="/assets/').replaceAll('<use href="/#','<use href="#');
const header = shared(page.match(/<header>[\s\S]*?<\/header>/)[0])
  .replace('<header>', '<header class="pinned">')
  .replace(/class="nav-download" href="[^"]+" hidden/, 'class="nav-download" href="/#install"');
const footer = shared(page.match(/<footer>[\s\S]*?<\/footer>/)[0]);
const symbols = page.match(/<symbol id="(?:arrow|kofi|next-icon|play)"[\s\S]*?<\/symbol>/g).join('\n');
const icon = name => '<svg aria-hidden="true"><use href="#' + name + '"/></svg>';

function captions(f) {
  let last = 0;
  return 'WEBVTT\n\n' + f.cues.map(([start,end,line]) => {
    assert(start >= last && end > start && end <= f.duration && line.trim(), f.id);
    last = end;
    return stamp(start) + ' --> ' + stamp(end) + '\n' + escape(line) + '\n';
  }).join('\n');
}

function transcript(f) {
  const segments = f.chapters ? f.chapters.map(([start,,,heading]) => ({start,heading,lines:[]})) : [];
  for (const [start,,line] of f.cues) {
    if (!f.chapters && (!segments.length || (start - segments.at(-1).start >= 5 && /[.!?]$/.test(segments.at(-1).lines.at(-1))))) {
      segments.push({start,lines:[]});
    }
    segments.findLast(part => part.start <= start).lines.push(line);
  }
  return segments.map(({start,heading,lines}) => {
    assert(lines.length, heading);
    return `<p><a href="?t=${start}#player" aria-label="Play from ${clock(start)}">${clock(start)}</a><span>${heading ? '<b>' + escape(heading) + '</b>' : ''}${escape(lines.join(' '))}</span></p>`;
  }).join('\n        ');
}

function watch(f, next, index) {
  const url = home + f.path;
  const title = f.title.includes('TailRove') ? f.title : f.title + ' | TailRove';
  const json = {
    '@context':'https://schema.org', '@type':'WebPage', '@id':url, url, name:title,
    description:f.description, inLanguage:'en', isPartOf:{'@id':home + '/#website'},
    mainEntity:{...video(f), transcript:f.cues.map(c => c[2]).join(' ')}
  };
  const guide = index ? '/#' + guides.get(f.id) : '/#install';
  return `<!DOCTYPE html>
<!-- Generated by scripts/build-watch.mjs -->
<html lang="en">
<head>
  <meta charset="utf-8">
  <meta name="viewport" content="width=device-width, initial-scale=1">
  <title>${escape(title)}</title>
  <meta name="description" content="${escape(f.description)}">
  <meta name="robots" content="max-video-preview:-1, max-image-preview:large">
  <meta name="theme-color" media="(prefers-color-scheme: light)" content="#fffaf5">
  <meta name="theme-color" media="(prefers-color-scheme: dark)" content="#190f25">
  <link rel="canonical" href="${url}">
  <link rel="sitemap" type="application/xml" href="/sitemap.xml">
  <link rel="alternate" type="text/plain" title="AI guide to TailRove" href="/llms.txt">
  <link rel="icon" href="/assets/icon.png">
  <link rel="preload" href="/assets/fonts/manrope-latin.woff2" as="font" type="font/woff2" crossorigin>
  <link rel="preload" href="${f.poster}" as="image" fetchpriority="high">
  <meta property="og:type" content="video.other">
  <meta property="og:site_name" content="TailRove">
  <meta property="og:url" content="${url}">
  <meta property="og:title" content="${escape(title)}">
  <meta property="og:description" content="${escape(f.description)}">
  <meta property="og:image" content="${home + f.poster}">
  <meta property="og:image:width" content="1280">
  <meta property="og:image:height" content="720">
  <meta property="og:image:alt" content="${escape(f.title)}">
  <meta property="og:video" content="${f.source}.mp4">
  <meta property="og:video:type" content="video/mp4">
  <meta property="video:duration" content="${f.duration}">
  <meta name="twitter:card" content="summary_large_image">
  <link rel="stylesheet" href="/style.css?v=1.8.0">
  <link rel="stylesheet" href="/watch.css">
  <script type="application/ld+json">
  ${JSON.stringify(json,null,2).replaceAll('\n','\n  ').replaceAll('<','\\u003c')}
  </script>
  <script src="/watch.js" defer></script>
</head>
<body>
<svg aria-hidden="true" class="symbols" xmlns="http://www.w3.org/2000/svg">
${symbols}
</svg>
<a class="skip" href="#player">Skip to video</a>
${header}
<main>
  <div class="cinema">
    <p class="eyebrow"><a href="/#tutorials">Tutorials</a> ${icon('next-icon')} ${index ? 'Lesson ' + index + ' of ' + (catalog.length - 1) : 'Product tour'} · <time datetime="${iso(f.duration)}">${clock(f.duration)}</time></p>
    <h1>${escape(f.title)}</h1>
    <div class="screen">
      <video id="player" data-film="${f.id}" width="1280" height="720" aria-label="${escape(f.title)}" controls playsinline preload="none" poster="${f.poster}">
        <source src="${f.source}.mp4" type="video/mp4">
        <source src="${f.source}.webm" type="video/webm">
        <track kind="captions" label="English" srclang="en" src="captions.vtt">
        <a href="${f.source}.mp4">Open the video</a>
      </video>
      <button type="button" class="start" aria-label="Play video" hidden>${icon('play')}</button>
    </div>
  </div>
  <div class="reading">
    <div>
      <p class="description">${escape(f.description)}</p>
      <p class="disclosure">Illustrated demo with AI-generated narration.</p>${f.id === 'updates' ? '\n      <p><a href="/#migration">Moving from TailRemote Client? Install TailRove manually.</a></p>' : ''}
      <a class="guide" href="${guide}">${index ? 'Read the steps' : 'Set up both Macs'} ${icon('next-icon')}</a>
      <details>
        <summary>${index ? 'Transcript' : 'Chapters and transcript'}</summary>
        <p class="credit">AI narration · English captions</p>
        ${transcript(f)}
      </details>
    </div>
    <aside aria-label="Next video">
      <a class="next" href="${next.path}">
        <span>Up next · ${clock(next.duration)}</span>
        <img src="${next.poster}" width="1280" height="720" loading="lazy" alt="">
        <strong>${escape(next.title)} ${icon('next-icon')}</strong>
      </a>
    </aside>
  </div>
</main>
${footer}
</body>
</html>
`;
}

function entry(f) {
  return `  <url>
    <loc>${home + f.path}</loc>
    <video:video>
      <video:thumbnail_loc>${home + f.poster}</video:thumbnail_loc>
      <video:title>${escape(f.title)}</video:title>
      <video:description>${escape(f.description)}</video:description>
      <video:content_loc>${f.source}.mp4</video:content_loc>
      <video:duration>${f.duration}</video:duration>
      <video:publication_date>${published}</video:publication_date>
    </video:video>
  </url>`;
}

for (const [i,f] of catalog.entries()) {
  const dir = f.path.slice(1);
  assert.equal(new URL(f.source).pathname, '/web/videos/' + (f.id === 'virtual' ? 'loop' : f.id));
  assert(readFileSync('.' + f.poster).length, f.id);
  if (!check) mkdirSync(dir, {recursive:true});
  output(dir + 'index.html', watch(f, catalog[(i + 1) % catalog.length], i));
  output(dir + 'captions.vtt', captions(f));
}
assert.deepEqual(readdirSync('watch').filter(name => !name.startsWith('.')).sort(), catalog.map(f => f.slug).sort());
output('sitemap.xml', `<?xml version="1.0" encoding="UTF-8"?>
<urlset xmlns="http://www.sitemaps.org/schemas/sitemap/0.9" xmlns:video="http://www.google.com/schemas/sitemap-video/1.1">
  <url><loc>${home}/</loc></url>
${catalog.map(entry).join('\n')}
</urlset>
`);

// Keep the inline guide and the dedicated player independently accessible.
const tour = catalog[0];
const updated = page.replace(/<script type="application\/ld\+json">([\s\S]*?)<\/script>/, (_, data) => {
  const graph = JSON.parse(data);
  graph['@graph'] = graph['@graph'].map(entity => {
    if (entity['@type'] === 'VideoObject') return video(tour);
    if (entity['@type'] === 'WebPage') entity.video = {'@id':video(tour)['@id']};
    return entity;
  });
  return '<script type="application/ld+json">\n  ' + JSON.stringify(graph,null,2).replaceAll('\n','\n  ') + '\n  </script>';
}).replace(/(<article [^>]*data-films="([^"]+)">[\s\S]*?)(?:\n          <p class="watch-link">.*?<\/p>)?\n        <\/article>/g,
  (_,body,id) => {
    const f = catalog.find(f => f.id === id);
    return body + `\n          <p class="watch-link"><a href="${f.path}" aria-label="Watch with transcript — ${escape(f.title)}">Watch with transcript</a></p>\n        </article>`;
  });
for (const f of catalog) assert(updated.includes('href="' + f.path + '"'), f.id);
output('index.html', updated);
console.log('Checked ' + catalog.length + ' videos, captions, homepage links and video sitemap.');
