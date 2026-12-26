const select = selector => document.querySelector(selector);
const reduceMotion = matchMedia('(prefers-reduced-motion: reduce)');
const header = select('header');
const download = select('.nav-download');
const sections = Array.from(header.querySelectorAll('a[href^="#"]'), link => ({
  link, target:document.getElementById(link.hash.slice(1))
}));
const home = sections[0].link;
const lastSection = sections.at(-1);
let currentSection;
const sky = select('.hero-intro');
let foregroundOffset;
header.classList.add('pinned');
function updateHeader() {
  // Follow the reading position, even when the URL still points to a previous lesson.
  const line = Math.max(96, Math.min(320, innerHeight * .3));
  const atEnd = scrollY > 0 && scrollY + innerHeight >= document.documentElement.scrollHeight - 1;
  // A short FAQ can stop near the middle of a tall screen. Opening an answer moves the page end.
  const active = atEnd ? lastSection : sections.findLast(section => {
    const threshold = section === lastSection ? Math.max(line, innerHeight / 2) : line;
    return section.target.getBoundingClientRect().top <= threshold;
  });
  const link = active?.link || home;
  header.classList.toggle('floating', scrollY > 10);
  // Move only the foreground ribbon. Keep the background tied to the two displays.
  const offset = reduceMotion.matches ? 0 : Math.round(Math.min(12, innerWidth * .014, Math.max(scrollY, 0) * .02));
  if (offset !== foregroundOffset) {
    sky.style.setProperty('--depth', offset + 'px');
    foregroundOffset = offset;
  }
  if (link === currentSection) return;
  const previous = currentSection;
  currentSection = link;
  const center = item => item.offsetLeft + item.offsetWidth / 2;
  const shift = previous && previous !== home && link !== home ? center(previous) - center(link) : 0;
  previous?.removeAttribute('aria-current');
  link.style.setProperty('--marker-from', shift + 'px');
  link.setAttribute('aria-current', 'location');
}
updateHeader();
window.addEventListener('scroll', updateHeader, {passive:true});
window.addEventListener('resize', updateHeader);
reduceMotion.addEventListener('change', updateHeader);
const sectionObserver = new ResizeObserver(updateHeader);
for (const {target} of sections) sectionObserver.observe(target);
// Reserve the actual pinned height if larger text makes the links wrap.
const barObserver = new ResizeObserver(() => {
  const top = parseFloat(getComputedStyle(header).top) || 0;
  const height = Math.ceil(header.offsetHeight + top);
  const root = document.documentElement;
  if (height > (top < 0 ? 64 : 76)) root.style.setProperty('--nav-space', height + 'px');
  else root.style.removeProperty('--nav-space');
});
barObserver.observe(header);

// Keep a download within reach once the main action leaves the viewport.
const actionObserver = new IntersectionObserver(([entry]) => {
  const hide = entry.intersectionRatio >= .9 || entry.boundingClientRect.top >= 64;
  if (hide === download.hidden) return;
  const links = header.querySelectorAll('nav a:not(.brand,.nav-download)');
  const before = links[0].getBoundingClientRect().left;
  download.hidden = hide;
  if (reduceMotion.matches || !header.animate) return;
  const shift = before - links[0].getBoundingClientRect().left;
  if (Math.abs(shift) < 2) return;
  for (const link of links) {
    link.animate([{transform:'translateX(' + shift + 'px)'}, {transform:'none'}],
      {duration:200, easing:'ease-out'});
  }
}, {rootMargin:'-64px 0px 0px', threshold:[0,.9]});
actionObserver.observe(select('.hero-actions'));

const brandObserver = new IntersectionObserver(([entry], observer) => {
  if (entry.intersectionRatio < .7) return;
  if (!reduceMotion.matches) entry.target.classList.add('lit');
  observer.disconnect();
}, {threshold:.7});
brandObserver.observe(select('.new-mark'));

const movie = select('.movie');
const video = movie.querySelector('video');
const pitch = window.pitchTimeline || {duration:216, chapters:[[0,'find','connections','Find your Mac']], cues:[]};
const playback = select('#playback');
// Resolve both formats beside the tour's direct MP4 link. Posters and captions stay on Pages.
const videoBase = new URL('.', playback.href);
const tutorials = window.tutorials || {};
const groups = [
  ['Connect to a Mac', ['discover','quick','pair','routes','recovery','wake']],
  ['Saved computers', ['library','preferences']],
  ['Keyboard and clipboard', ['keyboard','release','clipboard']],
  ['Displays and windows', ['fit','screens','layouts','virtual','sidecar','windows','workspace','restore']],
  ['Picture and sound', ['playback','motion','diagnostics','audio','grab']],
  ['Maintenance', ['updates']]
];
const relatedFilms = {
  find:'discover', project:'quick', discover:'discover', route:'routes', fit:'fit', keys:'keyboard',
  paste:'clipboard', space:'virtual', extend:'layouts', arrange:'screens', move:'windows', sound:'audio',
  grab:'grab', stats:'diagnostics', motion:'motion', hide:'workspace', restore:'restore',
  render:'library', home:'library', finish:'updates'
};

// Only attach a media source following an explicit request. Keep the guide available on failure.
const demo = document.createElement('video');
demo.playsInline = true;
demo.preload = 'none';
demo.className = 'demo';
function clock(seconds) {
  const value = Math.floor(seconds || 0);
  return Math.floor(value / 60) + ':' + String(value % 60).padStart(2, '0');
}

// Keep controls outside the picture so the illustrated instructions remain legible.
function transport(player, host) {
  const bar = document.createElement('div');
  bar.className = 'transport';
  bar.innerHTML = '<button type="button" aria-label="Play"><svg aria-hidden="true"><use href="#play"/></svg></button>' +
    '<input type="range" aria-label="Video position" value="0" min="0" step="0.1">' +
    '<time></time><button type="button" aria-label="Full screen"><svg aria-hidden="true"><use href="#expand"/></svg></button>';
  host.append(bar);
  const [toggle, expand] = bar.querySelectorAll('button');
  const scrubber = bar.querySelector('input');
  const time = bar.querySelector('time');
  const progress = document.createElement('div');
  progress.className = 'seek';
  scrubber.before(progress);
  progress.append(scrubber);
  const status = document.createElement('div');
  status.className = 'buffering';
  status.setAttribute('role', 'status');
  status.hidden = true;
  player.after(status);
  function loading(wait) {
    status.hidden = !wait;
    status.textContent = wait ? 'Loading video…' : '';
  }
  player.addEventListener('play', () => loading(player.readyState < 3));
  player.addEventListener('waiting', () => loading(!player.paused));
  for (const event of ['playing','pause','ended','error','emptied']) {
    player.addEventListener(event, () => loading(false));
  }
  player.controls = false;
  const playPause = () => {
    if (player.paused) player.play().catch(() => {});
    else player.pause();
  };
  toggle.addEventListener('click', playPause);
  player.addEventListener('click', () => { if (!player.controls) playPause(); });
  function sync() {
    const duration = Number.isFinite(player.duration) ? player.duration : player === video ? pitch.duration : tutorials[player.dataset.film]?.duration || 0;
    scrubber.max = duration;
    scrubber.value = player.currentTime;
    scrubber.setAttribute('aria-valuetext', clock(player.currentTime) + ' of ' + clock(duration));
    time.textContent = clock(player.currentTime) + ' / ' + clock(Math.round(duration));
    toggle.setAttribute('aria-label', player.paused ? (player.ended ? 'Replay' : 'Play') : 'Pause');
    toggle.querySelector('use').setAttribute('href', player.paused ? '#play' : '#pause');
  }
  for (const event of ['timeupdate','durationchange','play','pause','ended','emptied']) player.addEventListener(event, sync);
  scrubber.addEventListener('input', () => {
    if (player.readyState) player.currentTime = Number(scrubber.value);
  });
  expand.hidden = !document.fullscreenEnabled && !player.webkitEnterFullscreen;
  expand.addEventListener('click', async () => {
    try {
      if (document.fullscreenElement === host) await document.exitFullscreen();
      else if (document.fullscreenEnabled) await host.requestFullscreen();
      else player.webkitEnterFullscreen();
      player.controls = false;
    } catch {
      // WebKit can throw synchronously. Standard fullscreen can reject its promise.
      if (player.isConnected && !player.hidden) player.controls = true;
    }
  });
  document.addEventListener('fullscreenchange', () => {
    expand.setAttribute('aria-label', document.fullscreenElement === host ? 'Exit full screen' : 'Full screen');
  });
  sync();
  return bar;
}
const mainBar = transport(video, movie);
mainBar.hidden = true;

// Local cue data also works in a file preview. Use a native text track on iPhone in full screen.
function narration(player, bar) {
  const subtitle = document.createElement('div');
  subtitle.className = 'subtitles';
  subtitle.hidden = true;
  subtitle.lang = 'en';
  bar.before(subtitle);
  const sound = document.createElement('button');
  sound.type = 'button';
  sound.innerHTML = '<svg aria-hidden="true"><use href="#volume"/></svg>';
  function syncSound() {
    const silent = player.muted || player.volume === 0;
    sound.setAttribute('aria-label', silent ? 'Unmute narration' : 'Mute narration');
    sound.title = sound.getAttribute('aria-label');
    sound.querySelector('use').setAttribute('href', silent ? '#muted' : '#volume');
  }
  sound.addEventListener('click', () => {
    const mute = !player.muted && player.volume > 0;
    for (const item of players) {
      if (!mute && item.volume === 0) item.volume = 1;
      item.muted = mute;
    }
  });
  player.addEventListener('volumechange', syncSound);
  syncSound();
  const cc = document.createElement('button');
  cc.type = 'button';
  cc.className = 'cc';
  let cues = [];
  cc.setAttribute('aria-label', 'CC · English captions');
  cc.title = 'English captions';
  cc.setAttribute('aria-pressed', 'false');
  cc.textContent = 'CC';
  const nativeCaptions = window.VTTCue ? player.addTextTrack('captions', 'English', 'en') : null;
  function loadCues(next) {
    cues = next;
    cc.hidden = !cues.length;
    if (nativeCaptions) {
      nativeCaptions.mode = 'hidden';
      for (const cue of [...nativeCaptions.cues]) nativeCaptions.removeCue(cue);
      for (const cue of cues) nativeCaptions.addCue(new VTTCue(...cue));
    }
    syncSubtitle();
  }
  function syncSubtitle() {
    if (subtitle.hidden) return;
    const time = player.currentTime;
    const next = cues.find(([start,end]) => time >= start && time < end)?.[2] || '';
    if (subtitle.textContent !== next) subtitle.textContent = next;
  }
  function showCaptions(enabled) {
    subtitle.hidden = !enabled;
    cc.setAttribute('aria-pressed', String(enabled));
    syncSubtitle();
  }
  cc.addEventListener('click', () => {
    const enabled = subtitle.hidden;
    for (const audio of [tourAudio, lessonAudio]) audio.showCaptions(enabled);
    if (enabled && player === video && !document.fullscreenElement) fitTour();
  });
  player.addEventListener('webkitbeginfullscreen', () => {
    if (nativeCaptions && !subtitle.hidden) nativeCaptions.mode = 'showing';
  });
  player.addEventListener('webkitendfullscreen', () => {
    if (nativeCaptions) nativeCaptions.mode = 'hidden';
  });
  nativeCaptions?.addEventListener('cuechange', syncSubtitle);
  for (const event of ['timeupdate','seeked','loadedmetadata']) player.addEventListener(event, syncSubtitle);
  bar.lastElementChild.before(sound,cc);
  return {loadCues, showCaptions, subtitle, cc, sound};
}
const tourAudio = narration(video, mainBar);
const {loadCues, subtitle, cc, sound} = tourAudio;
loadCues(pitch.cues);
const demoBox = document.createElement('div');
demoBox.className = 'demo-box';
demoBox.append(demo);
const lessonBar = transport(demo, demoBox);
const lessonAudio = narration(demo, lessonBar);


// The tour offers one contextual link while playing. Keep its position when reading.
const chapters = document.createElement('div');
chapters.className = 'chapters';
chapters.innerHTML = '<select aria-label="Jump to chapter"></select>' +
  '<a id="chapter" hidden>Read guide</a>' +
  '<button type="button" aria-label="Close tour" title="Close tour"><svg aria-hidden="true"><use href="#close"/></svg></button>';
movie.append(chapters);
const chapterLink = select('#chapter');
const chapterMenu = chapters.querySelector('select');
const seek = mainBar.querySelector('.seek');
for (const [start,,,title] of pitch.chapters) {
  chapterMenu.add(new Option(clock(start) + '  ' + title, String(start)));
  if (start) {
    const tick = document.createElement('i');
    tick.style.left = (start / pitch.duration * 100) + '%';
    seek.append(tick);
  }
}
chapterMenu.addEventListener('change', () => {
  video.currentTime = Number(chapterMenu.value);
  chapter();
});
chapters.querySelector('button').addEventListener('click', closeTour);
chapterMenu.disabled = true;
video.addEventListener('loadedmetadata', () => { chapterMenu.disabled = false; });
video.addEventListener('emptied', () => { chapterMenu.disabled = true; });
const resume = document.createElement('button');
resume.className = 'resume';
resume.addEventListener('click', startPitch);
function chapter() {
  const [start, part, id, title] = pitch.chapters.findLast(([start]) => video.currentTime >= start) || pitch.chapters[0];
  const target = guides.get(relatedFilms[part])?.id || id;
  if (chapterLink.hash !== '#' + target) chapterLink.href = '#' + target;
  if (chapterMenu.value !== String(start)) {
    chapterMenu.value = String(start);
  }
  const label = 'Read guide · ' + title;
  if (chapterLink.title !== label) {
    chapterLink.title = label;
    chapterLink.setAttribute('aria-label', label);
  }
  chapterLink.hidden = video.hidden;
}
video.addEventListener('timeupdate', chapter);
video.addEventListener('seeked', chapter);
video.addEventListener('play', () => resume.remove());
chapterLink.addEventListener('click', event => {
  if (event.metaKey || event.ctrlKey || event.shiftKey || event.altKey) return;
  if (document.fullscreenElement === movie) document.exitFullscreen().catch(() => {});
  video.pause();
  if (video.ended) return;
  resume.textContent = 'Resume tour at ' + clock(video.currentTime);
  const target = document.getElementById(chapterLink.hash.slice(1));
  if (target.matches('article')) stage.before(resume);
  else target.querySelector('h2').after(resume);
});

const players = [video, demo];
const visibility = new IntersectionObserver(entries => {
  for (const entry of entries) {
    const {top, bottom, height} = entry.target.getBoundingClientRect();
    if (!entry.isIntersecting && height && (bottom <= 0 || top >= innerHeight)) entry.target.pause();
  }
});
for (const player of players) {
  player.addEventListener('play', () => {
    for (const other of players) if (other !== player) other.pause();
  });
  visibility.observe(player);
}
document.addEventListener('visibilitychange', () => {
  if (document.hidden) players.forEach(player => player.pause());
});

// A detached or cancelled player must not deliver late failures to the next view.
function releaseFilm(player) {
  if (!player.dataset.film) return;
  delete player.dataset.film;
  player.replaceChildren();
  player.load();
}

function playFilm(player, name) {
  if (player.dataset.film !== name) {
    player.dataset.film = name;
    const sources = ['webm', 'mp4'].map(format => {
      const source = document.createElement('source');
      source.type = 'video/' + format;
      source.src = new URL((name === 'virtual' ? 'loop' : name) + '.' + format, videoBase).href;
      return source;
    });
    sources[1].addEventListener('error', () => {
      if (sources[1].parentNode === player) unavailable(player);
    });
    player.replaceChildren(...sources);
    player.load();
    if (player === demo) lessonAudio.loadCues(tutorials[name].cues);
  }
  player.play().catch(error => {
    // If the browser blocks playback, the native controls still offer Play.
    if (error.name === 'NotSupportedError' && player.dataset.film === name) unavailable(player);
  });
}

function showRetry(kind, message) {
  select('#' + kind + '-error').textContent = message;
  const retry = select('#' + kind + '-retry');
  retry.hidden = false;
  retry.focus({preventScroll:true});
  retry.scrollIntoView({block:'center'});
}
function unavailable(player) {
  if (!player.dataset.film) return;
  if (player.hidden || !player.isConnected) {
    releaseFilm(player);
    return;
  }
  player.parentElement.querySelector('.buffering').hidden = true;
  player.pause();
  releaseFilm(player);
  if (player === video) {
    setTourOpen(false);
    showRetry('film', 'The tour could not load.');
  } else {
    demoBox.remove();
    cover.hidden = false;
    showRetry('lesson', 'This tutorial could not load. You can still read the steps below.');
  }
}
for (const player of players) player.addEventListener('error', () => unavailable(player));

const illustration = select('.display-pair');
const preview = select('#preview');
playback.setAttribute('role', 'button');
playback.setAttribute('aria-expanded', 'false');
playback.setAttribute('aria-controls', 'preview');
let resizeTour;
function setTourOpen(open) {
  if (open === !video.hidden) return;
  const before = preview.offsetHeight;
  resizeTour?.cancel();
  illustration.hidden = open;
  mainBar.hidden = video.hidden = !open;
  playback.setAttribute('aria-expanded', String(open));
  if (open) {
    if (!video.poster) video.poster = video.dataset.poster;
    tourAudio.showCaptions(cc.getAttribute('aria-pressed') === 'true');
    chapter();
  } else {
    video.pause();
    // Keep the playhead for a loaded tour. Abort a pending first load.
    if (video.readyState === 0) releaseFilm(video);
    subtitle.hidden = chapterLink.hidden = true;
    resume.remove();
  }
  if (!reduceMotion.matches && preview.animate) {
    const after = preview.offsetHeight;
    resizeTour = preview.animate([
      {height:before + 'px', overflow:'clip'},
      {height:after + 'px', overflow:'clip'}
    ], {duration:390, easing:'cubic-bezier(.22,.78,.18,1)'});
    if (open) movie.animate([{opacity:0, transform:'scale(.96)'}, {opacity:1, transform:'none'}],
      {duration:350, easing:'ease-out'});
  }
}
function closeTour() {
  if (document.fullscreenElement === movie) document.exitFullscreen().catch(() => {});
  setTourOpen(false);
  playback.focus({preventScroll:true});
  if (playback.getBoundingClientRect().top < header.getBoundingClientRect().bottom) {
    playback.scrollIntoView({block:'center'});
  }
}
select('#film-retry').addEventListener('click', startPitch);
function fitTour() {
  // The entrance animation scales the movie. Measure its final height instead.
  const top = preview.getBoundingClientRect().top + parseFloat(getComputedStyle(preview).paddingTop);
  const bottom = top + movie.offsetHeight;
  const clearance = header.getBoundingClientRect().bottom + 12;
  if (top >= clearance && bottom <= innerHeight) return;
  const shift = bottom + 14 - innerHeight;
  const actionsFit = playback.getBoundingClientRect().top - shift >= clearance;
  const offset = !actionsFit && movie.offsetHeight + clearance < innerHeight ? top - clearance : shift;
  window.scrollBy({top:offset, behavior:reduceMotion.matches ? 'instant' : 'smooth'});
}
function startPitch() {
  select('#film-retry').hidden = true;
  resume.remove();
  select('#film-error').textContent = '';
  setTourOpen(true);
  mainBar.querySelector('button').focus({preventScroll:true});
  playFilm(video, 'pitch');
  fitTour();
}
playback.addEventListener('click', event => {
  if (event.metaKey || event.ctrlKey || event.shiftKey || event.altKey) return;
  event.preventDefault();
  if (video.hidden) startPitch();
  else setTourOpen(false);
});
playback.addEventListener('keydown', event => {
  if (event.key === ' ') {
    event.preventDefault();
    if (!event.repeat) playback.click();
  }
});
movie.addEventListener('keydown', event => {
  if (event.key !== 'Escape' || document.fullscreenElement || video.webkitDisplayingFullscreen) return;
  closeTour();
});

// Each task has one permalink, one written guide and one optional lesson.
const guides = new Map([...document.querySelectorAll('[data-films]')].map(article => [article.dataset.films, article]));
const stage = select('#lesson-stage');
const cover = select('#lesson-cover');
const list = select('#lesson-list');
const filter = select('#lesson-filter');
const clear = select('#clear-filter');
const previous = select('#previous');
const next = select('#next');
const rows = new Map();
let currentLesson;
let results = [];

// Only completed lesson IDs stay in this browser. Private browsing may deny storage.
const progressKey = 'tailremote.watched.v1';
const progressPanel = select('.watch-status');
function readWatched() {
  try {
    const saved = JSON.parse(localStorage.getItem(progressKey) || '[]');
    return new Set(saved.filter(name => guides.has(name)));
  } catch {
    return new Set();
  }
}
let watched = readWatched();
function showProgress() {
  for (const [name, row] of rows) row.querySelector('.completed').hidden = !watched.has(name);
  progressPanel.hidden = !watched.size;
  progressPanel.querySelector('span').textContent = watched.size + ' of ' + rows.size + ' watched';
}
function saveProgress() {
  showProgress();
  try {
    if (watched.size) localStorage.setItem(progressKey, JSON.stringify([...watched]));
    else localStorage.removeItem(progressKey);
  } catch { /* Keep this session's progress in memory. */ }
}
demo.addEventListener('ended', () => {
  if (demo.isConnected && demo.dataset.film === currentLesson) {
    watched.add(currentLesson);
    saveProgress();
  }
});
progressPanel.querySelector('button').addEventListener('click', () => {
  watched.clear();
  saveProgress();
  filter.focus({preventScroll:true});
});
window.addEventListener('storage', event => {
  if (event.key === progressKey || event.key === null) {
    watched = readWatched();
    showProgress();
  }
});

// Crossfade only when the replacement poster has decoded, including during rapid browsing.
function changePoster(name) {
  const image = cover.querySelector('img');
  const url = 'video/' + name + '.webp';
  if (!image.src || !image.complete || reduceMotion.matches || !image.animate) {
    image.src = url;
    return;
  }
  const replacement = new Image();
  replacement.alt = '';
  replacement.src = url;
  replacement.decode().then(() => {
    if (currentLesson !== name || !image.isConnected) return;
    const frame = image.parentElement;
    frame.prepend(replacement);
    image.className = 'outgoing';
    const fade = image.animate([{opacity:1}, {opacity:0}], {duration:220,easing:'ease-out'});
    fade.onfinish = fade.oncancel = () => image.remove();
  }).catch(() => {
    if (currentLesson === name) image.src = url;
  });
}

function selectLesson(name) {
  currentLesson = name;
  demo.pause();
  if (demo.dataset.film !== name) releaseFilm(demo);
  demoBox.remove();
  select('#lesson-error').textContent = '';
  cover.hidden = false;
  select('#lesson-retry').hidden = true;
  const title = guides.get(name).querySelector('h3').textContent;
  demo.setAttribute('aria-label', title);
  for (const [key, article] of guides) article.hidden = key !== name;
  cover.setAttribute('aria-label', 'Play ' + title + ' · ' + clock(tutorials[name].duration));
  changePoster(name);
  cover.querySelector('time').textContent = clock(tutorials[name].duration);
  for (const [slug, row] of rows) row.setAttribute('aria-current', String(name === slug));
  const row = rows.get(name);
  const offset = row.getBoundingClientRect().top - list.getBoundingClientRect().top;
  if (offset < 0 || offset + row.offsetHeight > list.clientHeight) {
    list.scrollTop += offset - list.clientHeight / 2 + row.offsetHeight / 2;
  }
  updateSteps();
}

function choose(name) {
  if (!name) return;
  selectLesson(name);
  history.replaceState(null, '', '#' + guides.get(name).id);
  const bounds = stage.getBoundingClientRect();
  if (bounds.top < header.getBoundingClientRect().bottom || bounds.bottom > innerHeight) stage.scrollIntoView({block:'start'});
}
select('#lesson-retry').addEventListener('click', () => cover.click());
cover.addEventListener('click', () => {
  select('#lesson-retry').hidden = true;
  demo.poster = 'video/' + currentLesson + '.webp';
  select('#lesson-error').textContent = '';
  cover.hidden = true;
  stage.append(demoBox);
  playFilm(demo, currentLesson);
  lessonBar.querySelector('button').focus({preventScroll:true});
  const box = demoBox.getBoundingClientRect();
  if (box.top < header.getBoundingClientRect().bottom || box.bottom > innerHeight) demoBox.scrollIntoView({block:'center'});
});
previous.addEventListener('click', () => choose(results[results.indexOf(currentLesson) - 1]));
next.addEventListener('click', () => choose(results[results.indexOf(currentLesson) + 1]));

function updateSteps() {
  const index = results.indexOf(currentLesson);
  previous.disabled = index <= 0;
  next.disabled = !results.length || index === results.length - 1;
  const note = select('#current-lesson');
  note.hidden = index !== -1 || !currentLesson;
  if (!note.hidden) note.textContent = 'Current tutorial · ' + guides.get(currentLesson).querySelector('h3').textContent;
}
const aliases = {
  keyboard:'Windowed capture · Command Tab · Hyper Key · Remote Spaces · Accessibility',
  release:'Release keyboard · Return to local Mac', clipboard:'Clipboard · Copy paste · Command C · Command V',
  diagnostics:'Latency · Ping · Speed · Frame rate · Bandwidth', motion:'Stuttering · Buffering · Smooth video',
  virtual:'Add virtual display · Remove virtual display · Change resolution · Second monitor',
  layouts:'Dual monitors · Multiple screens · Side by side', screens:'Reorder monitors · Switch monitor',
  windows:'Window management · Move across screens', audio:'Sound · Volume', grab:'Mute remote speakers',
  pair:'LAN password · Local connection', discover:'Find a Mac · Local network permission',
  routes:'Wi-Fi · Tailscale connection', recovery:'Offline · Reconnect', updates:'Upgrade · Install update'
};
const searchIndex = new Map();
function normalize(text) {
  return text.toLowerCase().replaceAll('⌘',' command ').replace(/\bcmd\b/g,'command')
    .replace(/\bctrl\b/g,'control').replace(/\bopt\b/g,'option').replace(/[^a-z0-9]+/g,' ').trim();
}
function highlight(label, text, terms) {
  label.replaceChildren();
  for (const word of text.split(/(\s+|[-–])/)) {
    if (!word) continue;
    if (terms.some(term => normalize(word).startsWith(term))) {
      const mark = document.createElement('mark');
      mark.textContent = word;
      label.append(mark);
    } else label.append(word);
  }
}
function searchLessons() {
  const query = normalize(filter.value);
  const terms = query ? query.split(' ') : [];
  const ranked = [];
  for (const [name, row] of rows) {
    const {title, keywords, guide, narration} = searchIndex.get(name);
    const fields = [normalize(title), normalize(keywords), guide, narration];
    row.hidden = !terms.every(term => fields.some(field => field.includes(term)));
    if (row.hidden) continue;
    const match = fields.findIndex(field => field.includes(query));
    const score = fields[0] === query ? 0 : match < 0 ? 5 : match + 1;
    ranked.push({name,score});
    const label = row.querySelector('.lesson-name');
    highlight(label, title, terms);
    if (query && match === 1) {
      const hint = keywords.split(' · ').find(term => normalize(term).includes(query));
      if (hint) {
        const detail = document.createElement('small');
        highlight(detail, hint, terms);
        label.append(detail);
      }
    }
  }
  results = ranked.sort((a,b) => a.score - b.score).map(result => result.name);
  if (query) {
    list.replaceChildren(...results.map(name => rows.get(name)));
  } else {
    list.replaceChildren();
    for (const [topic, names] of groups) {
      const group = document.createElement('div');
      const heading = document.createElement('h3');
      heading.textContent = topic;
      group.append(heading, ...names.map(name => rows.get(name)));
      list.append(group);
    }
  }
  list.scrollTop = 0;
  clear.hidden = select('#no-results').hidden = results.length !== 0;
  select('#lesson-count').textContent = results.length ? results.length + (results.length === 1 ? ' lesson' : ' lessons') : 'No matches';
  updateSteps();
}
for (const suggestion of document.querySelectorAll('#no-results button')) {
  suggestion.addEventListener('click', () => {
    filter.value = suggestion.textContent;
    searchLessons();
    filter.focus();
  });
}
function clearSearch() {
  filter.value = '';
  searchLessons();
}
clear.addEventListener('click', () => { clearSearch(); filter.focus(); });
filter.addEventListener('input', searchLessons);
filter.addEventListener('keydown', event => {
  if (event.key === 'Enter' && results.length && !event.isComposing) {
    event.preventDefault();
    choose(results[0]);
    cover.focus({preventScroll:true});
  }
});
function buildIndex() {
  // Native lazy loading can fetch the whole scrollable list before anyone reaches it.
  const thumbnails = new IntersectionObserver((entries, observer) => {
    for (const {target, isIntersecting} of entries) {
      if (!isIntersecting) continue;
      target.src = target.dataset.src;
      observer.unobserve(target);
    }
  }, {rootMargin:'240px 0px'});
  for (const [, names] of groups) {
    for (const name of names) {
      const article = guides.get(name);
      const row = document.createElement('button');
      row.innerHTML = '<img width="64" height="36" loading="lazy" alt=""><span class="lesson-name"></span>' +
        '<svg class="completed" role="img" aria-label="Watched" viewBox="0 0 24 24" hidden><circle cx="12" cy="12" r="9"/><path d="m8 12 3 3 5-6"/></svg><time></time>';
      const thumbnail = row.querySelector('img');
      thumbnail.dataset.src = 'video/' + name + '.webp';
      thumbnails.observe(thumbnail);
      row.querySelector('time').textContent = clock(tutorials[name].duration);
      searchIndex.set(name, {
        title:article.querySelector('h3').textContent, keywords:aliases[name] || '',
        guide:normalize(article.textContent), narration:normalize(tutorials[name].cues.map(cue => cue[2]).join(' '))
      });
      row.setAttribute('aria-controls', article.id);
      row.addEventListener('click', event => {
        choose(name);
        if (event.detail === 0 || matchMedia('(max-width:760px)').matches) cover.focus({preventScroll:true});
      });
      rows.set(name, row);
    }
  }
  showProgress();
  for (const node of [stage, select('.lesson-index'), select('.lesson-steps'), select('.lesson-jump')]) node.hidden = false;
  searchLessons();
  selectLesson(rows.keys().next().value);
}
// The full written guide remains readable if the video manifest is missing.
if (groups.every(([,names]) => names.every(name => guides.has(name) && tutorials[name]))) buildIndex();

// Before the DNS switch, visitors on the legacy site need its working skill URL.
// Never derive an install instruction from an arbitrary preview or mirror origin.
if (location.origin === 'https://tailremoteclient.com') {
  const prompt = select('#agent-install code');
  prompt.textContent = prompt.textContent.replace('tailrove.com/', 'tailremoteclient.com/');
}

if (navigator.clipboard?.writeText) {
  for (const block of document.querySelectorAll('.command')) {
    const copy = block.querySelector('button');
    const label = copy.textContent;
    copy.hidden = false;
    let reset;
    copy.addEventListener('click', async () => {
      clearTimeout(reset);
      try {
        await navigator.clipboard.writeText(block.querySelector('code').textContent);
        copy.textContent = 'Copied';
      } catch {
        copy.textContent = 'Select and copy the text manually';
      }
      reset = setTimeout(() => { copy.textContent = label; }, 3500);
    });
  }
}

// Keep native details open until the closing animation finishes, including in WebKit.
const transitions = new WeakMap();
function setAnswer(item, expand) {
  const answer = item.querySelector('p');
  const running = transitions.get(item);
  if (reduceMotion.matches || !answer.animate) {
    running?.cancel();
    transitions.delete(item);
    item.removeAttribute('data-closing');
    item.open = expand;
    return;
  }
  const expanding = item.open && !item.hasAttribute('data-closing');
  if (expanding === expand) return;
  item.toggleAttribute('data-closing', !expand);
  if (running) {
    running.reverse();
    return;
  }
  item.open = true;
  const full = {height: answer.scrollHeight + 'px', opacity: 1};
  const empty = {height: '0px', opacity: 0};
  const animation = answer.animate(expand ? [empty, full] : [full, empty], {
    duration: 260, easing: 'cubic-bezier(.4,0,.2,1)', fill: 'both'
  });
  transitions.set(item, animation);
  animation.onfinish = () => {
    if (transitions.get(item) !== animation) return;
    item.open = !item.hasAttribute('data-closing');
    item.removeAttribute('data-closing');
    transitions.delete(item);
    animation.cancel();
  };
}
for (const item of document.querySelectorAll('#faq details')) {
  item.querySelector('summary').addEventListener('click', event => {
    event.preventDefault();
    setAnswer(item, !item.open || item.hasAttribute('data-closing'));
  });
}

function followLink() {
  const target = document.getElementById(location.hash.slice(1));
  if (target?.matches('#faq details')) setAnswer(target, true);
  const article = target?.closest('[data-films]');
  if (!article || !rows.size) return;
  clearSearch();
  selectLesson(article.dataset.films);
  const anchor = target === article ? (resume.parentElement === stage.parentElement ? resume : stage) : target;
  anchor.scrollIntoView({block:'start'});
  if (anchor === stage) cover.focus({preventScroll:true});
  else if (anchor === resume) resume.focus({preventScroll:true});
}
document.addEventListener('click', event => {
  const link = event.target.closest('a[href^="#"]');
  if (link && link.hash === location.hash && !event.metaKey && !event.ctrlKey && !event.shiftKey && !event.altKey) {
    // Repeated links don't fire hashchange. Only lessons need a custom scroll target.
    if (rows.size && document.getElementById(link.hash.slice(1))?.closest('[data-films]')) event.preventDefault();
    followLink();
  }
});
window.addEventListener('hashchange', followLink);
followLink();
