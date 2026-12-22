const $ = selector => document.querySelector(selector);
const reduced = matchMedia('(prefers-reduced-motion: reduce)');
const nav = $('#links');
const toggle = $('#toggle');
function menu(open) {
  nav.classList.toggle('open', open);
  toggle.setAttribute('aria-expanded', open);
  toggle.querySelector('use').setAttribute('href', open ? '#close' : '#menu');
}
toggle.onclick = () => menu(!nav.classList.contains('open'));
document.addEventListener('click', event => {
  if (!toggle.contains(event.target)) menu(false);
});
document.addEventListener('keydown', event => {
  if (event.key === 'Escape' && nav.classList.contains('open')) {
    menu(false);
    toggle.focus();
  }
});

// Draw two fans of fine curves around the central copy.
const waves = $('#waves');
const ribbons = Array.from({length: 40}, (_, i) => {
  const y = 160 + i * 6;
  return '<path opacity="' + (.14 + .24 * Math.sin(i / 13)) +
    '" d="M-20 ' + y + ' C300 ' + (580 - i * 10) + ' 320 ' +
    (240 + i * 7) + ' 740 490"/>';
}).join('');
waves.innerHTML = '<g><g stroke="#9070ff">' + ribbons +
  '</g><g style="animation:none" transform="translate(1440 45) scale(-1 1)" stroke="#627dff">' +
  ribbons + '</g></g>';

const feed = $('#feed');
const tabs = [...document.querySelectorAll('.switches [aria-pressed]')];
const motion = $('#motion');
const messages = [...feed.children].map(node => node.outerHTML);
const [question, request, response] = messages;
const syncDemo = $('.call').outerHTML;
const title = $('.room .roomhead');
const channel = title.innerHTML;
const searchText = 'in:launch Friday';
const typing = text => '<p class="typing">' + text + ' •••</p>';
const build = response.replace('All four builds passed. Ready for Friday.',
  'All four builds passed.<br>✓　Server　 ✓　Web<br>✓　iOS　　 ✓　Android');
const transcript = $('.quote').textContent.split(' ');
const scenes = [
  [question + request + typing('Scout is checking the builds'),
   question + request + response,
   question + request + response + typing('Maya is typing'),
   question + request + response + $('.thread article:nth-of-type(2)').outerHTML],
  [request + typing('Scout is checking the builds'), request + build,
   request + build + '<div class="rule">Release checklist · 2 of 3 complete</div>' + $('.steps').outerHTML],
  [syncDemo],
  [typing('Searching #launch'), '<div class="rule">2 results in #launch</div>' +
    (question + response).replaceAll('Friday', '<mark>Friday</mark>')]
];
function waveform(container) {
  container.innerHTML = Array.from({length: 85}, (_, n) => {
    const h = 6 + 68 * Math.sin(n / 84 * Math.PI) * (.55 + .45 * Math.sin(n * 2.34));
    return '<span style="height:' + h + 'px;animation-delay:-' + (n * .37 % 1.3) + 's"></span>';
  }).join('');
}
waveform($('.sync .wave'));

let paused = reduced.matches;
let scene = 0, elapsed = 0, stage = -1, manual = false;
const duration = 7200;
function caption(node, fraction) {
  const text = transcript.slice(0, 1 + Math.floor(transcript.length * fraction)).join(' ');
  if (node.textContent !== text) node.textContent = text;
}
function render() {
  const progress = Math.min(1, elapsed / duration);
  const frames = scenes[scene];
  const next = Math.min(frames.length - 1, Math.floor(progress * frames.length));
  if (stage !== next) {
    stage = next;
    feed.innerHTML = frames[next];
    if (!paused) feed.lastElementChild.classList.add('arrive');
    if (scene === 2) waveform($('#feed .wave'));
  }
  if (scene === 2) caption($('#feed .quote'), progress * 1.3);
  if (scene === 3) title.textContent = '⌕　' + searchText.slice(0, Math.floor(progress * 34));
  $('.switches').style.setProperty('--progress', progress);
}
function select(index, selectedByUser) {
  manual = selectedByUser;
  scene = index;
  stage = -1;
  elapsed = paused ? duration : 0;
  tabs.forEach((tab, i) => tab.setAttribute('aria-pressed', i === scene));
  title.innerHTML = channel;
  render();
}
tabs.forEach((tab, i) => tab.onclick = () => select(i, true));
function updateMotion() {
  document.body.classList.toggle('paused', paused);
  motion.setAttribute('aria-label', paused ? 'Play animations' : 'Pause animations');
  motion.querySelector('use').setAttribute('href', paused ? '#play' : '#pause');
}
motion.onclick = () => {
  paused = !paused;
  manual = false;
  updateMotion();
};
reduced.onchange = () => {
  paused = reduced.matches;
  updateMotion();
  if (paused) {
  }
  select(scene, false);
  if (paused) caption($('.sync .quote'), 1);
};
updateMotion();
select(0, false);

$('.hero').onpointermove = event => {
  if (paused || event.pointerType !== 'mouse' || reduced.matches) return;
  waves.style.setProperty('--x', (event.clientX / innerWidth - .5) * 22 + 'px');
  waves.style.setProperty('--y', (event.clientY / innerHeight - .5) * 16 + 'px');
};

const visible = new Set();
let timer, voiceTime = 0;
function tick() {
  if (paused || document.hidden) return;
  if (visible.has($('.demo')) && (!manual || elapsed < duration)) {
    elapsed += 50;
    if (!manual && elapsed >= duration) select((scene + 1) % tabs.length, false);
    else render();
  }
  if (visible.has($('.sync')) && voiceTime < 5000) {
    voiceTime += 50;
    caption($('.sync .quote'), voiceTime / 5000);
  }
}
const observer = new IntersectionObserver(entries => {
  for (const entry of entries) {
    const section = entry.target;
    if (entry.isIntersecting) visible.add(section);
    else visible.delete(section);
    section.classList.toggle('visible', entry.isIntersecting);
    if (section.matches('.sky')) section.classList.toggle('resting', !entry.isIntersecting);
    if (section.matches('.reveal') && entry.isIntersecting && !paused) section.classList.add('playing');
  }
  clearInterval(timer);
  if (visible.has($(".demo")) || visible.has($(".sync"))) timer = setInterval(tick, 50);
});
document.querySelectorAll('.demo,.reveal,.sky').forEach(section => observer.observe(section));
