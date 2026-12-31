(() => {
  'use strict';

  const $ = (id) => document.getElementById(id);
  const TOKEN_KEY = 'moodiaryNasToken';
  const state = {
    token: localStorage.getItem(TOKEN_KEY) || '',
    random: null,
    seen: [],
    query: '',
    offset: 0,
    total: 0,
    loading: false,
  };

  const MOODS = {
    great: ['很棒', '😄'],
    good: ['不错', '🙂'],
    okay: ['一般', '😐'],
    bad: ['不太好', '😕'],
    awful: ['很糟', '😞'],
  };

  function escapeHtml(value) {
    return String(value ?? '')
      .replaceAll('&', '&amp;')
      .replaceAll('<', '&lt;')
      .replaceAll('>', '&gt;')
      .replaceAll('"', '&quot;')
      .replaceAll("'", '&#39;');
  }

  function inlineMarkdown(text) {
    let s = text;
    s = s.replace(/`([^`]+)`/g, '<code>$1</code>');
    s = s.replace(/\*\*([^*]+)\*\*/g, '<strong>$1</strong>');
    s = s.replace(/__([^_]+)__/g, '<strong>$1</strong>');
    s = s.replace(/~~([^~]+)~~/g, '<del>$1</del>');
    s = s.replace(/(^|[^*])\*([^*\n]+)\*/g, '$1<em>$2</em>');
    s = s.replace(/!\[([^\]]*)\]\(([^)]+)\)/g, (_, alt, src) => {
      const label = alt || src;
      return `<span class="img-chip" title="${escapeHtml(src)}">🖼 ${label}</span>`;
    });
    s = s.replace(/\[([^\]]+)\]\(([^)\s]+)\)/g, (whole, label, url) => {
      if (/^https?:\/\//i.test(url)) {
        return `<a href="${url}" target="_blank" rel="noopener noreferrer">${label}</a>`;
      }
      return label;
    });
    return s;
  }

  function markdownToHtml(markdown) {
    const lines = String(markdown ?? '').replace(/\r\n?/g, '\n').split('\n');
    const out = [];
    let paragraph = [];
    let listType = null;
    let inCode = false;
    let codeLines = [];
    let quoteLines = [];

    const flushParagraph = () => {
      if (!paragraph.length) return;
      out.push(`<p>${paragraph.map(inlineMarkdown).join('<br>')}</p>`);
      paragraph = [];
    };
    const closeList = () => {
      if (listType) out.push(`</${listType}>`);
      listType = null;
    };
    const flushQuote = () => {
      if (!quoteLines.length) return;
      out.push(`<blockquote>${quoteLines.map(inlineMarkdown).join('<br>')}</blockquote>`);
      quoteLines = [];
    };
    const flushAll = () => { flushParagraph(); closeList(); flushQuote(); };

    for (const rawLine of lines) {
      const fence = rawLine.match(/^\s*```/);
      if (fence) {
        if (!inCode) { flushAll(); inCode = true; codeLines = []; }
        else { out.push(`<pre><code>${escapeHtml(codeLines.join('\n'))}</code></pre>`); inCode = false; codeLines = []; }
        continue;
      }
      if (inCode) { codeLines.push(rawLine); continue; }
      const line = escapeHtml(rawLine);
      if (!line.trim()) { flushAll(); continue; }
      const heading = line.match(/^\s*(#{1,6})\s+(.*)$/);
      if (heading) {
        flushAll();
        const level = Math.min(heading[1].length, 3);
        out.push(`<h${level}>${inlineMarkdown(heading[2].trim())}</h${level}>`);
        continue;
      }
      if (/^\s*([-*_])(\s*\1){2,}\s*$/.test(line)) { flushAll(); out.push('<hr>'); continue; }
      const quote = line.match(/^\s*&gt;\s?(.*)$/);
      if (quote) { flushParagraph(); closeList(); quoteLines.push(quote[1]); continue; }
      flushQuote();
      const bullet = line.match(/^\s*[-*+]\s+(.*)$/);
      const ordered = line.match(/^\s*\d+[.)]\s+(.*)$/);
      if (bullet || ordered) {
        flushParagraph();
        const nextType = bullet ? 'ul' : 'ol';
        if (listType !== nextType) { closeList(); out.push(`<${nextType}>`); listType = nextType; }
        out.push(`<li>${inlineMarkdown((bullet || ordered)[1])}</li>`);
        continue;
      }
      closeList();
      paragraph.push(line);
    }
    if (inCode) out.push(`<pre><code>${escapeHtml(codeLines.join('\n'))}</code></pre>`);
    flushAll();
    return out.join('\n');
  }

  function moodHtml(mood) {
    const entry = MOODS[mood];
    return entry ? `<span class="mood-pill">${entry[1]} ${entry[0]}</span>` : '';
  }

  function formatTime(value) {
    if (!value) return '';
    const match = String(value).match(/^(\d{4})-(\d{2})-(\d{2})[T ](\d{2}):(\d{2})/);
    if (!match) return String(value);
    const date = new Date(Number(match[1]), Number(match[2]) - 1, Number(match[3]));
    const weekdays = ['周日', '周一', '周二', '周三', '周四', '周五', '周六'];
    return `${match[1]}年${Number(match[2])}月${Number(match[3])}日 ${weekdays[date.getDay()]} ${match[4]}:${match[5]}`;
  }

  function toast(message, duration = 3200) {
    const el = $('toast');
    el.textContent = message;
    el.hidden = false;
    clearTimeout(toast.timer);
    toast.timer = setTimeout(() => { el.hidden = true; }, duration);
  }

  async function api(path, options = {}) {
    const headers = { Authorization: `Bearer ${state.token}`, ...(options.headers || {}) };
    if (options.body !== undefined) headers['Content-Type'] = 'application/json';
    const response = await fetch(path, {
      method: options.method || 'GET',
      headers,
      body: options.body !== undefined ? JSON.stringify(options.body) : undefined,
    });
    let data = null;
    try { data = await response.json(); } catch (_) {}
    if (response.status === 401) {
      logout('登录已失效，请重新输入令牌');
      throw new Error('未授权');
    }
    if (!response.ok) {
      const message = data?.error?.message || `请求失败（HTTP ${response.status}）`;
      const error = new Error(message);
      error.status = response.status;
      error.data = data;
      throw error;
    }
    return data;
  }

  function logout(message = '') {
    state.token = '';
    localStorage.removeItem(TOKEN_KEY);
    $('app').hidden = true;
    $('loginGate').hidden = false;
    $('tokenInput').value = '';
    if (message) {
      $('loginError').textContent = message;
      $('loginError').hidden = false;
    }
  }

  function syncLabel(status) {
    if (!status) return '未知';
    if (!status.enabled) return 'WebDAV 同步未启用';
    if (!status.configured) return '未配置 WebDAV';
    if (status.phase === 'ready') {
      if (status.lastSuccessAt) {
        return `已同步 · ${formatShort(status.lastSuccessAt)}`;
      }
      return '同步就绪';
    }
    if (status.phase === 'syncing') return '正在同步…';
    if (status.phase === 'blocked') return `同步受阻 · ${status.message || ''}`;
    if (status.phase === 'error') return `同步出错 · ${status.message || ''}`;
    return status.phase;
  }

  function formatShort(iso) {
    const d = new Date(iso);
    if (Number.isNaN(d.getTime())) return iso;
    const pad = (n) => String(n).padStart(2, '0');
    return `${pad(d.getMonth() + 1)}-${pad(d.getDate())} ${pad(d.getHours())}:${pad(d.getMinutes())}`;
  }

  function applySyncStatus(status) {
    const dot = $('syncDot');
    dot.className = 'dot';
    if (!status || !status.enabled) dot.classList.add('warn');
    else if (status.phase === 'error' || status.phase === 'blocked') dot.classList.add('bad');
    else if (status.phase === 'ready') dot.classList.add('ok');
    else dot.classList.add('warn');
    $('syncText').textContent = syncLabel(status);
    $('syncText').title = status?.message || '';
  }

  async function loadStatus() {
    try {
      const info = await api('/api/v1/info');
      applySyncStatus(info.sync);
    } catch (error) {
      if (error.message !== '未授权') $('syncText').textContent = '状态不可用';
    }
  }

  async function syncNow() {
    const btn = $('syncBtn');
    btn.disabled = true;
    btn.textContent = '同步中…';
    try {
      const data = await api('/api/v1/sync', { method: 'POST' });
      applySyncStatus(data.sync);
      toast(data.result?.ok ? '同步完成' : `同步未完全成功：${data.result?.message || ''}`);
      if (data.result?.ok) await loadDiaries(true);
    } catch (error) {
      toast(error.message);
    } finally {
      btn.disabled = false;
      btn.textContent = '同步';
    }
  }

  function renderDiaryHeader(d, extra = '') {
    const tags = Array.isArray(d.tags) ? d.tags : [];
    return `
      <div class="diary-meta-row">
        <span>${formatTime(d.timeLocal || d.time)}</span>
        ${moodHtml(d.mood)}
        ${d.categoryName ? `<span>· ${escapeHtml(d.categoryName)}</span>` : ''}
        ${tags.map((tag) => `<span class="tag">${escapeHtml(tag)}</span>`).join('')}
        ${extra}
      </div>`;
  }

  function renderRandom(d) {
    const card = $('randomCard');
    if (!d) {
      card.className = 'diary-card placeholder';
      card.innerHTML = '这里还没有可回顾的日记。先写一篇，或者等手机同步过来。';
      $('openDetailBtn').hidden = true;
      $('randomMeta').textContent = '';
      return;
    }
    card.className = 'diary-card';
    const body = d.markdown || d.content || d.excerpt || '（这篇日记没有正文）';
    card.innerHTML = `${renderDiaryHeader(d)}<div class="markdown-body">${markdownToHtml(body)}</div>`;
    $('openDetailBtn').hidden = !d.id;
    $('randomMeta').textContent = `来自 ${formatTime(d.timeLocal || d.time)} 的一篇日记`;
  }

  async function loadRandom(resetSeen = false) {
    const btn = $('randomBtn');
    btn.disabled = true;
    if (resetSeen) state.seen = [];
    try {
      const params = new URLSearchParams();
      if (state.seen.length) params.set('excludeIds', state.seen.slice(-60).join(','));
      if ($('onThisDay').checked) params.set('onThisDay', 'true');
      if ($('olderOnly').checked) params.set('olderThanDays', '365');
      let data = await api(`/api/v1/diaries/random?${params}`);
      if (!data.diary && state.seen.length) {
        state.seen = [];
        params.delete('excludeIds');
        data = await api(`/api/v1/diaries/random?${params}`);
      }
      state.random = data.diary || null;
      if (state.random?.id) state.seen.push(state.random.id);
      renderRandom(state.random);
      if (!state.random && (($('onThisDay').checked) || ($('olderOnly').checked))) {
        toast('没有符合筛选条件的日记，试试取消筛选');
      }
    } catch (error) {
      if (error.message !== '未授权') toast(error.message);
      if (!$('randomCard').innerHTML.trim()) $('randomCard').textContent = '随机回顾加载失败';
    } finally {
      btn.disabled = false;
    }
  }

  function renderEntry(d) {
    const title = (d.excerpt || '').split('\n').find((line) => line.trim()) || '（无标题）';
    return `
      <button class="entry" type="button" data-id="${escapeHtml(d.id)}">
        <div class="entry-meta">
          <span>${formatTime(d.timeLocal || d.time)}</span>
          ${moodHtml(d.mood)}
          ${(Array.isArray(d.tags) ? d.tags : []).map((tag) => `<span class="tag">${escapeHtml(tag)}</span>`).join('')}
        </div>
        <div class="entry-title">${escapeHtml(title.replace(/^#+\s*/, ''))}</div>
        <div class="entry-excerpt">${escapeHtml((d.excerpt || '').replace(/^#+\s*.*\n?/, '').trim())}</div>
      </button>`;
  }

  async function loadDiaries(reset = false) {
    if (reset) { state.offset = 0; }
    if (state.loading) return;
    state.loading = true;
    try {
      const params = new URLSearchParams({ limit: '10', offset: String(state.offset) });
      if (state.query) params.set('query', state.query);
      const data = await api(`/api/v1/diaries?${params}`);
      const list = $('diaryList');
      if (reset) list.innerHTML = '';
      const hits = Array.isArray(data.hits) ? data.hits : [];
      if (reset && !hits.length) {
        list.innerHTML = `<div class="empty">${state.query ? '没有找到相关日记。' : '还没有同步到日记。'}</div>`;
      }
      const wrapper = document.createElement('div');
      wrapper.innerHTML = hits.map(renderEntry).join('');
      for (const el of wrapper.querySelectorAll('.entry')) {
        el.addEventListener('click', () => openDetail(el.dataset.id));
      }
      list.append(...wrapper.children);
      state.offset += hits.length;
      state.total = data.total ?? state.offset;
      $('searchMeta').textContent = data.totalIsLowerBound ? `至少 ${data.total} 篇` : `${data.total ?? hits.length} 篇`;
      $('loadMore').hidden = !data.hasMore;
    } catch (error) {
      if (error.message !== '未授权') {
        $('diaryList').innerHTML = `<div class="empty">读取失败：${escapeHtml(error.message)}</div>`;
      }
    } finally {
      state.loading = false;
    }
  }

  async function openDetail(id) {
    try {
      const data = await api(`/api/v1/diaries/${encodeURIComponent(id)}?contentFormat=markdown`);
      const d = data.diaries && data.diaries[0];
      if (!d) { toast('没有找到这篇日记'); return; }
      $('modalBody').innerHTML = `${renderDiaryHeader(d)}<div class="markdown-body">${markdownToHtml(d.content || '')}</div>`;
      $('modal').hidden = false;
      document.body.style.overflow = 'hidden';
    } catch (error) {
      if (error.message !== '未授权') toast(error.message);
    }
  }

  function closeModal() {
    $('modal').hidden = true;
    document.body.style.overflow = '';
  }

  async function loadCategories() {
    try {
      const data = await api('/api/v1/categories');
      const list = Array.isArray(data.categories) ? data.categories : (Array.isArray(data.results) ? data.results : []);
      const select = $('composeCategory');
      for (const item of list) {
        if (!item || item.deleted || !item.id) continue;
        const option = document.createElement('option');
        option.value = item.id;
        option.textContent = item.name || item.categoryName || item.title || '未命名分类';
        select.append(option);
      }
    } catch (_) { /* categories are optional */ }
  }

  function setDefaultTime() {
    const now = new Date();
    const pad = (n) => String(n).padStart(2, '0');
    const value = `${now.getFullYear()}-${pad(now.getMonth() + 1)}-${pad(now.getDate())}T${pad(now.getHours())}:${pad(now.getMinutes())}`;
    if (!$('composeTime').value) $('composeTime').value = value;
  }

  async function submitCompose(event) {
    event.preventDefault();
    const text = $('composeText').value;
    if (!text.trim()) return;
    const button = $('composeBtn');
    const hint = $('composeHint');
    button.disabled = true;
    hint.textContent = '正在写入…';
    const body = { markdown: text };
    const time = $('composeTime').value;
    if (time) body.time = time.replace('T', ' ');
    if ($('composeMood').value) body.mood = $('composeMood').value;
    const tags = $('composeTags').value.split(/[,，、\s]+/).map((s) => s.trim()).filter(Boolean);
    if (tags.length) body.tags = [...new Set(tags)];
    if ($('composeCategory').value) body.categoryId = $('composeCategory').value;
    const idempotencyKey = (globalThis.crypto && crypto.randomUUID) ? crypto.randomUUID() : `web-${Date.now()}-${Math.random()}`;
    try {
      const data = await api('/api/v1/diaries', {
        method: 'POST',
        headers: { 'Idempotency-Key': idempotencyKey },
        body,
      });
      if (!data.ok) {
        const failure = (data.results || []).find((r) => r && r.ok === false);
        throw new Error(failure?.error || '写入失败');
      }
      toast(data.sync?.ok ? '日记已写入并同步到 WebDAV' : '日记已写入 NAS，WebDAV 将在后台重试同步');
      $('composeText').value = '';
      $('composeTags').value = '';
      hint.textContent = '已保存 ✓';
      setTimeout(() => { if (hint.textContent === '已保存 ✓') hint.textContent = ''; }, 3000);
      loadCategories();
      await loadDiaries(true);
      if (!$('randomCard').classList.contains('placeholder')) { /* keep current memory */ }
      else { loadRandom(true); }
      loadStatus();
    } catch (error) {
      hint.textContent = '';
      if (error.message !== '未授权') toast(`写入失败：${error.message}`, 5000);
    } finally {
      button.disabled = false;
    }
  }

  function bindEvents() {
    $('loginForm').addEventListener('submit', async (event) => {
      event.preventDefault();
      const value = $('tokenInput').value.trim();
      if (!value) return;
      state.token = value;
      $('loginError').hidden = true;
      try {
        await api('/api/v1/info');
        localStorage.setItem(TOKEN_KEY, value);
        startApp();
      } catch (error) {
        if (error.message === '未授权') return;
        state.token = '';
        $('loginError').textContent = error.message;
        $('loginError').hidden = false;
      }
    });
    $('randomBtn').addEventListener('click', () => loadRandom(false));
    $('onThisDay').addEventListener('change', () => loadRandom(true));
    $('olderOnly').addEventListener('change', () => loadRandom(true));
    $('openDetailBtn').addEventListener('click', () => { if (state.random?.id) openDetail(state.random.id); });
    $('searchForm').addEventListener('submit', (event) => {
      event.preventDefault();
      state.query = $('searchInput').value.trim();
      loadDiaries(true);
    });
    $('loadMore').addEventListener('click', () => loadDiaries(false));
    $('syncBtn').addEventListener('click', syncNow);
    $('logoutBtn').addEventListener('click', () => logout());
    $('composeForm').addEventListener('submit', submitCompose);
    $('modal').addEventListener('click', (event) => { if (event.target.closest('[data-close]')) closeModal(); });
    document.addEventListener('keydown', (event) => { if (event.key === 'Escape') closeModal(); });
  }

  function startApp() {
    $('loginGate').hidden = true;
    $('app').hidden = false;
    setDefaultTime();
    loadStatus();
    loadCategories();
    loadDiaries(true);
    loadRandom(true);
  }

  bindEvents();
  if (state.token) startApp(); else $('loginGate').hidden = false;
})();
