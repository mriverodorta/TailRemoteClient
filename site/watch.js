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
    const watched = new Set(JSON.parse(localStorage.getItem(key) || '[]'));
    watched.add(player.dataset.film);
    localStorage.setItem(key, JSON.stringify([...watched]));
  } catch { /* Private browsing can disable storage. */ }
});
