const select = selector => document.querySelector(selector);
const views = [...document.querySelectorAll('.switch button')];
const screens = [...document.querySelectorAll('.screens button')];
const layouts = [...document.querySelectorAll('.layouts button')];
const hints = {
  single: 'The other desktop stays open while its video pauses. Choose Combined to bring it back.',
  combined: 'One Mac, two desktops. Choose a number in the toolbar to see that display alone.',
  windows: 'Each desktop has its own window. Select a display to bring it forward.'
};
const savedLayouts = new Map();
let layout = 'combined';
let activeScreen = 0;
const captions = [
  select('#caption').textContent,
  'In full screen, move the pointer to the top for controls. Click the frame rate to inspect the stream.',
  null,
  'Click a toolbar reading to compare decode time, frame rate, network delay and traffic.'
];

function preview(index, computer) {
  if (computer) {
    select('#hostname').textContent = computer;
    select('#route').textContent = computer === 'Studio Mini' ? 'LAN' : 'Tail';
    const saved = savedLayouts.get(computer);
    chooseScreen(0, saved || 'single');
    if (saved) index = 2;
  }
  select('#discover').hidden = index !== 0;
  select('#desktop').hidden = index === 0;
  select('#display-map').hidden = index !== 2;
  select('#diagnostics').hidden = index !== 3;
  select('#stats').setAttribute('aria-pressed', index === 3);
  views.forEach((item, i) => item.setAttribute('aria-pressed', i === index));
  select('#caption').textContent = index === 2 ? hints[layout] : captions[index];
}

const monitors = screens.map((screen, index) => {
  const button = document.createElement('button');
  const label = 'Display ' + (index + 1) + ', ' + screen.dataset.name;
  screen.setAttribute('aria-label', label);
  button.setAttribute('aria-label', label + ', ' + screen.dataset.size);
  button.title = screen.dataset.name;
  const icon = document.createElement('span');
  icon.textContent = screen.textContent;
  const name = document.createElement('span');
  name.textContent = screen.dataset.name;
  screen.append(name);
  const size = document.createElement('span');
  size.textContent = screen.dataset.size;
  button.append(icon, size);
  select('#monitors').append(button);
  button.addEventListener('click', () => {
    chooseScreen(index, layout === 'windows' ? 'windows' : 'single');
    preview(2);
  });
  screen.addEventListener('click', () => chooseScreen(index));
  return button;
});

function chooseScreen(index, mode = layout) {
  activeScreen = index;
  layout = mode;
  if (mode !== 'single') savedLayouts.set(select('#hostname').textContent, mode);
  select('#display-map').dataset.layout = mode;
  layouts.forEach(button => button.setAttribute('aria-pressed', button.dataset.layout === mode));
  if (!select('#display-map').hidden) select('#caption').textContent = hints[mode];
  screens.forEach((item, i) => {
    item.hidden = mode === 'single' && i !== index;
    item.setAttribute('aria-pressed', i === index);
    monitors[i].setAttribute('aria-pressed', i === index);
  });
  select('#desktop').dataset.screen = index + 1;
  select('#screen-name').textContent = screens[index].dataset.name + ' · ' + screens[index].dataset.size;
}
layouts.forEach(button => button.addEventListener('click', () => chooseScreen(activeScreen, button.dataset.layout)));
chooseScreen(0);
preview(2);
views.forEach((item, index) => item.addEventListener('click', () => {
  if (index === 2 && select('#display-map').hidden) chooseScreen(activeScreen, 'combined');
  preview(index);
}));
select('.switch').hidden = false;
const tryDisplays = select('#try-displays');
tryDisplays.hidden = false;
tryDisplays.addEventListener('click', () => {
  chooseScreen(0, 'combined');
  preview(2);
  // Move focus after the browser follows the preview anchor.
  requestAnimationFrame(() => layouts[1].focus({preventScroll: true}));
});
document.querySelectorAll('[data-host]').forEach(button => {
  button.hidden = false;
  button.addEventListener('click', () => {
    preview(1, button.dataset.host);
    monitors[0].focus({preventScroll: true});
  });
});
select('#stats').addEventListener('click', () => preview(select('#diagnostics').hidden ? 3 : 1));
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
  if (['#privacy', '#displays', '#workspace'].includes(location.hash)) select(location.hash).open = true;
}
window.addEventListener('hashchange', openQuestion);
openQuestion();
