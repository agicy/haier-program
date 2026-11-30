const $ = (sel) => document.querySelector(sel);

const messagesEl = $('#messages');
const emptyEl = $('#empty');
const inputEl = $('#input');
const sendBtn = $('#send');
const stopBtn = $('#stop');
const footStatus = $('#footStatus');
const sidebar = $('#sidebar');
const scrim = $('#scrim');
const statToks = $('#statToks');
const statMem = $('#statMem');
const statQuant = $('#statQuant');
const statNpuText = $('#statNpuText');
const footNpu = $('#footNpu');

const params = new URLSearchParams(location.search);
const demoMode = params.has('demo');

let busy = false;
let controller = null;
let mockTimer = null;

const DEMO_ANSWER =
  '杭州是浙江省省会，位于钱塘江下游、京杭大运河南端。\n\n' +
  '• 西湖、京杭大运河和良渚古城，让它既有江南气质，也有历史厚度。\n' +
  '• 数字经济、电商和制造业发达，城市节奏快，但生活气息很足。\n' +
  '• 春天看西湖，秋天闻桂花，晚上沿运河散步都很舒服。';

const MOCK_ANSWERS = [
  '这是一个示例回答：MiniCPM4-0.5B 在 RK3588 NPU 上以流式方式返回结果。',
  '示例：先给出结论，再补充两点理由。真实回答由 zone1 的 Python 推理服务生成。',
  '示例：我会用简洁的中文回答，每个问题独立处理，不携带上下文。',
];

function setStatus(text) {
  footStatus.textContent = text;
}

function scrollToBottom() {
  messagesEl.scrollTop = messagesEl.scrollHeight;
}

function hideEmpty() {
  emptyEl.classList.add('hidden');
}

function showEmpty() {
  emptyEl.classList.remove('hidden');
}

function addMessage(role, text = '') {
  const row = document.createElement('div');
  row.className = `msg ${role}`;

  const avatar = document.createElement('div');
  avatar.className = 'avatar';
  avatar.textContent = role === 'user' ? '你' : 'AI';

  const bubble = document.createElement('div');
  bubble.className = 'bubble';
  bubble.textContent = text;

  if (role === 'user') {
    row.append(bubble, avatar);
  } else {
    row.append(avatar, bubble);
  }

  messagesEl.append(row);
  scrollToBottom();
  return bubble;
}

function clearMessages() {
  messagesEl.querySelectorAll('.msg').forEach((node) => node.remove());
  showEmpty();
  setStatus('就绪');
}

function closeDrawer() {
  document.body.classList.remove('drawer-open');
}

function openDrawer() {
  document.body.classList.add('drawer-open');
}

function setBusy(value) {
  busy = value;
  sendBtn.classList.toggle('hidden', value);
  stopBtn.classList.toggle('hidden', !value);
  inputEl.setAttribute('aria-busy', String(value));
}

function stopGeneration() {
  if (controller) {
    controller.abort();
    controller = null;
  }
  if (mockTimer) {
    clearInterval(mockTimer);
    mockTimer = null;
  }
  document.querySelectorAll('.bubble.streaming').forEach((el) => el.classList.remove('streaming'));
  setBusy(false);
  setStatus('已停止');
}

function mockStream(bubble, text) {
  bubble.classList.add('streaming');
  let i = 0;
  mockTimer = setInterval(() => {
    i = Math.min(text.length, i + 2);
    bubble.textContent = text.slice(0, i);
    scrollToBottom();
    if (i >= text.length) {
      clearInterval(mockTimer);
      mockTimer = null;
      bubble.classList.remove('streaming');
      setBusy(false);
      setStatus('示例完成');
    }
  }, 14);
}

function parseDelta(payload) {
  if (!payload || payload === '[DONE]') return null;
  let data;
  try {
    data = JSON.parse(payload);
  } catch {
    return payload;
  }
  if (typeof data === 'string') return data;
  if (typeof data.token === 'string') return data.token;
  const choice = data.choices && data.choices[0];
  if (choice) {
    if (choice.delta && typeof choice.delta.content === 'string') return choice.delta.content;
    if (choice.message && typeof choice.message.content === 'string') return choice.message.content;
    if (typeof choice.text === 'string') return choice.text;
  }
  if (typeof data.content === 'string') return data.content;
  if (data.error) return `\n[错误: ${typeof data.error === 'string' ? data.error : JSON.stringify(data.error)}]`;
  return '';
}

async function streamAnswer(question, bubble) {
  controller = new AbortController();
  bubble.classList.add('streaming');
  setStatus('生成中…');

  try {
    const res = await fetch('/api/chat', {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ question }),
      signal: controller.signal,
    });

    if (!res.ok || !res.body) {
      throw new Error(`HTTP ${res.status}`);
    }

    const reader = res.body.getReader();
    const decoder = new TextDecoder();
    let buffer = '';
    let done = false;

    while (!done) {
      const { done: streamDone, value } = await reader.read();
      if (streamDone) break;
      buffer += decoder.decode(value, { stream: true });

      let idx;
      while ((idx = buffer.indexOf('\n\n')) >= 0) {
        const block = buffer.slice(0, idx);
        buffer = buffer.slice(idx + 2);
        for (const line of block.split('\n')) {
          if (!line.startsWith('data:')) continue;
          const payload = line.slice(5).trim();
          if (payload === '[DONE]') {
            done = true;
            break;
          }
          const delta = parseDelta(payload);
          if (delta) {
            bubble.textContent += delta;
            scrollToBottom();
          }
        }
      }
    }

    if (!bubble.textContent.trim()) {
      bubble.textContent = '（模型返回了空内容）';
    }
    setStatus('完成');
  } catch (err) {
    if (err && err.name === 'AbortError') {
      setStatus('已停止');
    } else {
      bubble.textContent += `\n\n[连接失败: ${err.message || err}]`;
      setStatus('连接失败');
    }
  } finally {
    bubble.classList.remove('streaming');
    controller = null;
    setBusy(false);
    scrollToBottom();
    loadStatus();
  }
}

function sendQuestion(raw) {
  const question = String(raw || '').trim();
  if (!question || busy) return;

  messagesEl.querySelectorAll('.msg').forEach((node) => node.remove());
  hideEmpty();
  addMessage('user', question);
  const bubble = addMessage('assistant', '');
  inputEl.value = '';
  inputEl.style.height = 'auto';
  setBusy(true);
  closeDrawer();

  if (demoMode || location.protocol === 'file:') {
    const idx = Math.floor(Math.random() * MOCK_ANSWERS.length);
    mockStream(bubble, MOCK_ANSWERS[idx]);
  } else {
    streamAnswer(question, bubble);
  }
}

function newChat() {
  stopGeneration();
  clearMessages();
  inputEl.value = '';
  inputEl.style.height = 'auto';
  inputEl.focus();
  closeDrawer();
}

function autoResize() {
  inputEl.style.height = 'auto';
  inputEl.style.height = `${Math.min(inputEl.scrollHeight, 130)}px`;
}

async function loadStatus() {
  if (demoMode) {
    statToks.textContent = '45.3';
    statMem.textContent = '535';
    statQuant.textContent = 'W8A8';
    statNpuText.textContent = 'RK3588 NPU';
    footNpu.textContent = '示例 · 官方基准';
    return;
  }

  try {
    const res = await fetch('/api/status', { cache: 'no-store' });
    if (!res.ok) throw new Error(`status ${res.status}`);
    const status = await res.json();
    statToks.textContent = status.tok_s == null ? '—' : Number(status.tok_s).toFixed(1);
    statMem.textContent = status.memory_mb == null ? '—' : String(Math.round(status.memory_mb));
    statQuant.textContent = status.quant || 'W8A8';
    statNpuText.textContent = status.npu_ready ? 'NPU ready' : 'NPU 未就绪';
    footNpu.textContent = status.npu_ready ? 'NPU ready' : 'NPU 未就绪';
  } catch {
    statToks.textContent = '—';
    statMem.textContent = '—';
    statNpuText.textContent = '后端离线';
    footNpu.textContent = '后端离线';
  }
}

/* ---------- events ---------- */

sendBtn.addEventListener('click', () => sendQuestion(inputEl.value));
stopBtn.addEventListener('click', stopGeneration);
inputEl.addEventListener('input', autoResize);
inputEl.addEventListener('keydown', (event) => {
  if (event.key === 'Enter' && !event.shiftKey) {
    event.preventDefault();
    sendQuestion(inputEl.value);
  }
});

$('#newChat').addEventListener('click', newChat);
$('#newChatTop').addEventListener('click', newChat);
$('#menu').addEventListener('click', openDrawer);
scrim.addEventListener('click', closeDrawer);
document.addEventListener('keydown', (event) => {
  if (event.key === 'Escape') closeDrawer();
  if ((event.metaKey || event.ctrlKey) && event.key.toLowerCase() === 'k') {
    event.preventDefault();
    newChat();
  }
});

document.querySelectorAll('.suggestions button').forEach((button) => {
  button.addEventListener('click', () => {
    inputEl.value = button.dataset.q || button.textContent;
    sendQuestion(inputEl.value);
  });
});

/* keep layout stable when Android WebView keyboard opens */
function syncViewport() {
  const height = window.visualViewport ? window.visualViewport.height : window.innerHeight;
  document.documentElement.style.setProperty('--vvh', `${height}px`);
}
syncViewport();
window.visualViewport?.addEventListener('resize', syncViewport);
window.addEventListener('resize', syncViewport);

/* screenshot/demo mode: one completed Q&A, no history */
if (demoMode) {
  hideEmpty();
  addMessage('user', '用三句话介绍杭州。');
  addMessage('assistant', DEMO_ANSWER);
  setStatus('示例 · 45.3 tok/s');
  setBusy(false);
  loadStatus();
} else {
  setStatus('就绪');
  loadStatus();
}
