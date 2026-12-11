const steps = [
  ['先把这轮要用的内容装好', 'Side 读取自己的工作区规则、用户启用的技能和工具说明，再和你的问题一起组织成本轮请求。'],
  ['核对凭据，再送到你选的渠道', 'Side 用本机令牌连到 Bridge。Bridge 找到模型对应的地址与 API Key，把请求翻译成供应商能读的格式。'],
  ['边生成边回复', '模型可以分段送回文字，或者请求执行工具。Bridge 把这些事件翻译给 Codex，最后交付完成或中断的状态。'],
  ['回复进对话，回执进仪表', 'Codex 把正文保存进这份资料的会话。Westworld 读取活动回执，已发射的粒子继续飞到接收口；实时字速则直接读取输出数据。']
];
const buttons = [...document.querySelectorAll('[data-step]')];
const title = document.querySelector('#step-title');
const text = document.querySelector('#step-text');
const run = document.querySelector('#run-flow');
let timer;
function showStep(index) {
  buttons.forEach((button, i) => {
    if (i === index) button.setAttribute('aria-current', 'step');
    else button.removeAttribute('aria-current');
  });
  title.textContent = steps[index][0];
  text.textContent = steps[index][1];
}
function stop() {
  clearInterval(timer);
  timer = undefined;
  run.textContent = '播放请求示意';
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
