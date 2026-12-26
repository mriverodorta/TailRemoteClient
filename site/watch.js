// The native controls, captions and transcript also work without JavaScript.
const player = document.querySelector('#player');
const start = document.querySelector('.start');
const header = document.querySelector('header');
function updateHeader() {
  header.classList.toggle('floating', scrollY > 10);
}
updateHeader();
window.addEventListener('scroll', updateHeader, {passive:true});

start.hidden = false;
player.addEventListener('play', () => { start.hidden = true; }, {once:true});
start.addEventListener('click', () => {
  player.focus({preventScroll:true});
  player.play().catch(() => { start.hidden = true; });
});

// Shared transcript links cue the video without autoplaying it.
function seek(url) {
  if (!url.searchParams.has('t')) return;
  const seconds = Number(url.searchParams.get('t'));
  if (Number.isFinite(seconds) && seconds >= 0) player.currentTime = seconds;
}
seek(new URL(location.href));
for (const link of document.querySelectorAll('details a')) {
  link.addEventListener('click', event => {
    if (event.metaKey || event.ctrlKey || event.shiftKey || event.altKey) return;
    event.preventDefault();
    seek(new URL(link.href));
    player.focus({preventScroll:true});
    player.scrollIntoView({block:'center'});
    player.play().catch(() => { start.hidden = true; });
  });
}

document.addEventListener('visibilitychange', () => {
  if (document.hidden) player.pause();
});
player.addEventListener('ended', () => {
  if (player.dataset.film === 'pitch') return;
  try {
    const key = 'tailremote.watched.v1';
    const raw = localStorage.getItem(key);
    let saved;
    try { saved = JSON.parse(raw); } catch { /* Repair malformed progress on completion. */ }
    const isLesson = id => typeof id === 'string' && /^[a-z][a-z0-9-]{0,31}$/.test(id) && id !== 'pitch';
    const watched = new Set(Array.isArray(saved) ? saved.filter(isLesson) : []);
    watched.add(player.dataset.film);
    localStorage.setItem(key, JSON.stringify([...watched]));
  } catch { /* Private browsing can disable storage. */ }
});

// Keep the original narration and captions intact, and explain the new opt-in setting.
if (player.dataset.film === 'clipboard') {
  const note = document.createElement('p');
  note.textContent = 'This video shows the default text-only setup. ';
  const link = document.createElement('a');
  link.href = '/#file-transfers';
  link.textContent = 'Learn how to enable file and image transfers';
  note.append(link, '.');
  document.querySelector('.guide').after(note);
}
