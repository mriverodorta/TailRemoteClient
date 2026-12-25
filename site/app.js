const select = selector => document.querySelector(selector);
const views = [...document.querySelectorAll('.switch button')];
const captions = [
  select('#caption').textContent,
  'In full screen, move the pointer to the top for controls. Click the frame rate to inspect the stream.',
  'Click a toolbar reading to compare decode time, frame rate, network delay and traffic.'
];

function preview(index, computer) {
  if (computer) {
    select('#hostname').textContent = computer;
    select('#route').textContent = computer === 'Studio Mini' ? 'LAN' : 'Tail';
  }
  select('#discover').hidden = index !== 0;
  select('#desktop').hidden = index === 0;
  select('#diagnostics').hidden = index !== 2;
  select('#stats').setAttribute('aria-pressed', index === 2);
  views.forEach((item, i) => item.setAttribute('aria-pressed', i === index));
  select('#caption').textContent = captions[index];
}

views.forEach((item, index) => item.addEventListener('click', () => preview(index)));
select('.switch').hidden = false;
document.querySelectorAll('[data-host]').forEach(button => {
  button.hidden = false;
  button.addEventListener('click', () => {
    preview(1, button.dataset.host);
    select('#stats').focus({preventScroll: true});
  });
});
select('#stats').addEventListener('click', () => preview(select('#diagnostics').hidden ? 2 : 1));
select('#disconnect').addEventListener('click', () => {
  preview(0);
  select('[data-host]').focus({preventScroll: true});
});

const copy = select('#copy');
if (navigator.clipboard?.writeText) {
  copy.hidden = false;
  let reset;
  copy.addEventListener('click', async () => {
    clearTimeout(reset);
    try {
      await navigator.clipboard.writeText(select('.command code').textContent);
      copy.textContent = 'Copied';
    } catch {
      copy.textContent = 'Select and copy the command manually';
    }
    reset = setTimeout(() => { copy.textContent = 'Copy command'; }, 3500);
  });
}
function openQuestion() {
  if (location.hash === '#privacy') select('#privacy').open = true;
}
window.addEventListener('hashchange', openQuestion);
openQuestion();
