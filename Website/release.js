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

const gallery = {
  console: ['哆啦中枢公开版主控制台', 'Token Bridge 主控制台'],
  bridge: ['哆啦中枢的 API 本地网关', '发布模型'],
  modules: ['MCP 与 Skills 管理', '扩展管理'],
  local: ['本地模型入口', '离线权重与运行时'],
  float: ['本机性能与服务调用浮窗', '本机性能 · 服务调用']
};
const galleryButtons = [...document.querySelectorAll('[data-gallery]')];
const galleryImage = document.getElementById('gallery-image');
galleryButtons.forEach(button => button.addEventListener('click', () => {
  const image = 'media/' + button.dataset.gallery + '.png';
  const [alt, caption] = gallery[button.dataset.gallery];
  galleryButtons.forEach(item => item.setAttribute('aria-pressed', String(item === button)));
  galleryImage.src = image;
  galleryImage.alt = alt;
  document.getElementById('gallery-link').href = image;
  document.getElementById('gallery-caption').textContent = caption;
}));
