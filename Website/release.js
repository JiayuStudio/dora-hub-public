const steps = [
  '读取工作区规则，整理本轮请求。',
  '校验本机令牌，把请求转给所选渠道。',
  '分段返回文字或工具请求。',
  '保存回复，在浮窗更新调用状态。'
];
const buttons = [...document.querySelectorAll('[data-step]')];
const text = document.querySelector('#step-text');
const run = document.querySelector('#run-flow');
let timer;
function showStep(index) {
  buttons.forEach((button, i) => {
    if (i === index) button.setAttribute('aria-current', 'step');
    else button.removeAttribute('aria-current');
  });
  text.textContent = steps[index];
}
function stop() {
  clearInterval(timer);
  timer = undefined;
  run.textContent = '播放示意';
}
buttons.forEach((button, index) => button.addEventListener('click', () => {
  stop();
  showStep(index);
}));
run.addEventListener('click', () => {
  if (timer) { stop(); return; }
  let position = 0;
  showStep(position);
  run.textContent = '暂停示意';
  timer = setInterval(() => {
    position += 1;
    showStep(position);
    if (position === steps.length - 1) stop();
  }, 1450);
});

const $ = selector => document.querySelector(selector);
const image = $('#gallery-image');
const popup = $('#viewer');
const menu = $('#menu');
function toggleMenu(expanded) {
  menu.setAttribute('aria-expanded', String(expanded));
  $('#nav').classList.toggle('open', expanded);
}
menu.onclick = () => toggleMenu(menu.getAttribute('aria-expanded') !== 'true');
document.addEventListener('click', e => { if (!e.target.closest('#menu')) toggleMenu(false); });
document.addEventListener('keydown', e => { if (e.key === 'Escape') toggleMenu(false); });
document.querySelectorAll('[data-gallery]').forEach(button => {
  button.onclick = () => {
    for (const tab of document.querySelectorAll('[data-gallery]')) tab.setAttribute('aria-pressed', String(button === tab));
    image.src = 'media/' + button.dataset.gallery + '.webp?v=400';
    image.alt = button.textContent + ' · 公开版演示界面';
  };
});
function showImage(el) {
  const zoom = popup.querySelector('img');
  zoom.src = el.closest("a")?.href || el.src;
  zoom.alt = el.alt || el.parentElement.textContent;
  popup.showModal();
}
$('#enlarge').onclick = () => showImage(image);
popup.onclick = e => { if (e.target === popup) popup.close(); };
document.querySelectorAll('.skin-list a,.signals-grid a').forEach(a => {
  a.onclick = e => {
    if (e.metaKey || e.ctrlKey) return;
    e.preventDefault(); showImage(a.querySelector('img'));
  };
});
const movie = $('#movie');
const chapters = [...document.querySelectorAll('[data-time]')];
const jump = t => {
  movie.currentTime = t;
  movie.play().catch(() => { /* Browser controls remain available. */ });
};
chapters.forEach(ch => { ch.onclick = () => jump(Number(ch.dataset.time)); });
movie.addEventListener('timeupdate', () => {
  const active = chapters.filter(ch => movie.currentTime >= Number(ch.dataset.time)).pop();
  for (const item of chapters) item.setAttribute('aria-pressed', String(item === active));
});
$('#play').onclick = () => jump(0);
const sky = $('#sky');
const ctx = sky.getContext('2d');
const reduce = matchMedia('(prefers-reduced-motion: reduce)');
let w, h, raf, inView = true;
function fit() {
  const scale = Math.min(window.devicePixelRatio, 2);
  w = sky.clientWidth; h = sky.clientHeight;
  sky.width = w * scale; sky.height = h * scale;
  ctx.setTransform(scale, 0, 0, scale, 0, 0);
  draw(0);
}
function draw(time) {
  cancelAnimationFrame(raf);
  ctx.clearRect(0,0,w,h);
  const small = w < 890, cx = w * (small ? .56 : .765), cy = h * (small ? .67 : .48);
  let seed = 139;
  const rnd = () => ((seed = seed * 16807 % 2147483647) / 2147483647);
  for(let i=0; i < Math.ceil(w*.24); i++){
    const x = rnd()*w, y = rnd()*h, r = rnd();
    ctx.fillStyle = 'rgba(188,221,255,'+(.12+r*.5)+')';
    ctx.beginPath(); ctx.arc(x,y,.25+r*.9,0,Math.PI*2); ctx.fill();
  }
  ctx.save(); ctx.translate(cx,cy); ctx.rotate(-.37);
  const rx = Math.min(950, Math.max(430,w*.57)), ry = Math.min(285,w*.18+58);
  const beam = ctx.createLinearGradient(-rx,0,rx,0);
  beam.addColorStop(0,'#62dfff00'); beam.addColorStop(.21,'#62caff');
  beam.addColorStop(.53,'#a57bff'); beam.addColorStop(.84,'#70b1ff'); beam.addColorStop(1,'#2396ff00');
  for(let i=0; i<16; i++){
    const a=rx*(.73+i*.028), b=ry*(.76+i*.028);
    ctx.strokeStyle=beam;ctx.lineWidth=i===4?1.3:.6;
    ctx.globalAlpha=i===4?.62:.08+rnd()*.25;
    ctx.beginPath();ctx.ellipse(0,0,a,b,i*.012,0,Math.PI*2);ctx.stroke();
    if(i%3) continue;
    const start= i*2.43 + (reduce.matches?0:time*.000085*(i%2?1:-1));
    ctx.save();ctx.rotate(i*.012);
    for(let j=0;j<42;j++){
      const t = start-j*.003*(i%2?1:-1);
      ctx.globalAlpha=.95*(1-j/42)**2;
      ctx.fillStyle = i%2?'#ffc786':'#93eeff';
      ctx.beginPath();ctx.arc(Math.cos(t)*a,Math.sin(t)*b,1.8-j*.029,0,2*Math.PI);ctx.fill();
    }
    ctx.restore();
  }
  ctx.restore();ctx.globalAlpha=1;
  if(!reduce.matches && inView && !document.hidden) raf=requestAnimationFrame(draw);
}
new IntersectionObserver(entries => { inView=entries[0].isIntersecting; draw(performance.now()); }).observe(sky);
document.addEventListener('visibilitychange',() => draw(performance.now()));
reduce.addEventListener('change',fit);
new ResizeObserver(fit).observe(sky);
fit();
