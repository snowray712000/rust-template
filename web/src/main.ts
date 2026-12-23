import './style.css';

/** 寫入操作（POST 等）一律帶這個標頭（防 CSRF），本機免登入時也要帶。 */
const REQUESTED = { 'X-Rust-Template-Requested': '1' };

const $ = <T extends HTMLElement = HTMLElement>(id: string) => document.getElementById(id) as T;

interface AuthState {
  local: boolean;
  loggedIn: boolean;
  admin: boolean;
  https: boolean;
  defaultPassword: boolean;
}

interface UpdateInfo {
  current: string;
  latest: string;
  hasUpdate: boolean;
  canApply: boolean;
  url: string;
  reason?: string | null;
}

/** 失敗時取出後端的 `{ error }` 訊息。 */
async function api<T>(path: string, init?: RequestInit): Promise<T> {
  const r = await fetch(path, init);
  const text = await r.text();
  if (!r.ok) {
    let msg = `${r.status} ${r.statusText}`;
    try {
      msg = (JSON.parse(text) as { error?: string }).error ?? msg;
    } catch {
      /* 不是 JSON */
    }
    throw new Error(msg);
  }
  try {
    return JSON.parse(text) as T;
  } catch {
    return text as unknown as T;
  }
}

function post<T>(path: string, body?: unknown): Promise<T> {
  return api<T>(path, {
    method: 'POST',
    headers: { ...REQUESTED, ...(body === undefined ? {} : { 'Content-Type': 'application/json' }) },
    body: body === undefined ? undefined : JSON.stringify(body),
  });
}

// ---------------------------------------------------------------- 狀態

let auth: AuthState | null = null;

async function refreshAuth() {
  try {
    auth = await api<AuthState>('/api/auth');
  } catch {
    auth = null;
  }
  const st = $('auth-state');
  const loginBtn = $<HTMLButtonElement>('login-btn');
  const logoutBtn = $<HTMLButtonElement>('logout-btn');
  // 本機：不顯示登入畫面；遠端未登入：顯示登入入口
  if (!auth) {
    st.textContent = '';
    loginBtn.hidden = logoutBtn.hidden = true;
  } else if (auth.local) {
    st.textContent = '本機（管理者）';
    loginBtn.hidden = logoutBtn.hidden = true;
  } else if (auth.loggedIn) {
    st.textContent = '已登入';
    loginBtn.hidden = true;
    logoutBtn.hidden = false;
  } else {
    st.textContent = '訪客';
    loginBtn.hidden = false;
    logoutBtn.hidden = true;
  }
  $('default-pw-warning').hidden = !auth?.defaultPassword;
  // 管理按鈕：未登入的遠端不顯示
  document.querySelectorAll<HTMLElement>('[data-admin]').forEach((el) => (el.hidden = !auth?.admin));
}

async function refreshHealth() {
  try {
    $('health').textContent = await api<string>('/api/health');
  } catch (e) {
    $('health').textContent = `失敗：${(e as Error).message}`;
  }
}

async function loadVersion(): Promise<string> {
  const v = String(await api<string>('/api/version')).trim();
  $('version').textContent = `v${v}`;
  return v;
}

// ---------------------------------------------------------------- 登入

function setupLogin() {
  const dlg = $<HTMLDialogElement>('login-dialog');
  const pw = $<HTMLInputElement>('login-password');
  const errEl = $('login-error');
  $('login-btn').onclick = () => {
    errEl.textContent = '';
    pw.value = '';
    dlg.showModal();
    pw.focus();
  };
  $('login-cancel').onclick = () => dlg.close();
  $<HTMLFormElement>('login-form').onsubmit = async (ev) => {
    ev.preventDefault();
    errEl.textContent = '';
    try {
      await post('/api/login', { password: pw.value });
      dlg.close();
      await refreshAuth();
      await checkUpdate(false);
    } catch (e) {
      errEl.textContent = (e as Error).message;
    }
  };
  $('logout-btn').onclick = async () => {
    await post('/api/logout').catch(() => {});
    await refreshAuth();
    await checkUpdate(false);
  };
}

// ---------------------------------------------------------------- 更新

let update: UpdateInfo | null = null;

async function checkUpdate(force: boolean): Promise<UpdateInfo | null> {
  const btn = $<HTMLButtonElement>('update-btn');
  try {
    update = await api<UpdateInfo>(`/api/update${force ? '?force=1' : ''}`);
    btn.classList.toggle('has-update', update.hasUpdate);
    btn.textContent = update.hasUpdate ? `⬆ 有新版 v${update.latest}` : '檢查更新';
  } catch (e) {
    update = null;
    if (force) throw e;
  }
  return update;
}

function setupUpdate() {
  const dlg = $<HTMLDialogElement>('update-dialog');
  const msg = $('upd-msg');
  const apply = $<HTMLButtonElement>('upd-apply');

  const render = () => {
    $('upd-current').textContent = update ? `v${update.current}` : '…';
    $('upd-latest').textContent = update ? `v${update.latest}` : '…';
    const link = $<HTMLAnchorElement>('upd-link');
    link.href = update?.url ?? '#';
    link.textContent = update?.url ? 'GitHub Release' : '—';
    apply.hidden = !update?.canApply;
    if (!update) return;
    if (!update.hasUpdate) msg.textContent = '已是最新版。';
    else if (update.reason) msg.textContent = update.reason;
    else if (!update.canApply) msg.textContent = '有新版。需要管理者權限才能更新（請先登入）。';
    else msg.textContent = '';
  };

  $('update-btn').onclick = async () => {
    msg.textContent = '查詢中…';
    apply.hidden = true;
    dlg.showModal();
    try {
      await checkUpdate(true);
      render();
    } catch (e) {
      msg.textContent = (e as Error).message;
    }
  };
  $('upd-close').onclick = () => dlg.close();

  apply.onclick = async () => {
    if (!update) return;
    const target = update.latest;
    apply.disabled = true;
    msg.textContent = `下載並更新到 v${target}…`;
    try {
      await post<{ version: string }>('/api/update');
    } catch (e) {
      msg.textContent = `更新失敗：${(e as Error).message}`;
      apply.disabled = false;
      return;
    }
    // 每秒輪詢 /api/version，新版起來就 reload；超過 60 秒算失敗
    const start = Date.now();
    const tick = async () => {
      const sec = Math.round((Date.now() - start) / 1000);
      msg.textContent = `已更新，等待新版重新啟動…（${sec} 秒）`;
      try {
        const v = String(await api<string>('/api/version')).trim();
        if (v === target) {
          location.reload();
          return;
        }
      } catch {
        /* 重啟中，連不上是正常的 */
      }
      if (Date.now() - start > 60_000) {
        msg.textContent = '等待超過 60 秒，新版沒有起來。請到伺服器查看（tmux attach）。';
        apply.disabled = false;
        return;
      }
      setTimeout(tick, 1000);
    };
    setTimeout(tick, 1000);
  };
}

// ---------------------------------------------------------------- 更新紀錄

interface Release {
  title: string;
  /** 版本號中間那一碼是偶數（x.偶數.y）：勾「細節」才顯示。 */
  detail: boolean;
  items: string[];
}

/** 解析 doc/Versions.md：`## x.y.z…` 開一個版本，其下每個非空行是一條。 */
function parseChangelog(md: string): Release[] {
  const releases: Release[] = [];
  for (const line of md.split('\n')) {
    const head = /^##\s+(v?\d+\.(\d+)\.\d+.*)$/.exec(line.trim());
    if (head) releases.push({ title: head[1], detail: Number(head[2]) % 2 === 0, items: [] });
    else if (line.trim()) releases.at(-1)?.items.push(line.trim().replace(/^[-*]\s+/, ''));
  }
  return releases;
}

/** 一條內容：反引號包住的部分顯示成 <code>。 */
function changelogItem(text: string): HTMLLIElement {
  const li = document.createElement('li');
  text.split('`').forEach((part, i) => {
    if (i % 2 === 0) return li.append(part);
    const code = document.createElement('code');
    code.textContent = part;
    li.append(code);
  });
  return li;
}

function setupChangelog() {
  const detail = $<HTMLInputElement>('changelog-detail');
  const list = $('changelog-list');
  let releases: Release[] = [];

  const render = () => {
    const shown = releases.filter((r) => detail.checked || !r.detail);
    list.replaceChildren(
      ...shown.flatMap((r) => {
        const h = document.createElement('h4');
        h.textContent = r.title;
        const ul = document.createElement('ul');
        ul.append(...r.items.map(changelogItem));
        return [h, ul];
      }),
    );
    if (!shown.length) {
      const p = document.createElement('p');
      p.className = 'muted';
      p.textContent = releases.length ? '目前沒有主要版本的紀錄，勾選「細節」可看其他版本。' : '沒有更新紀錄。';
      list.append(p);
    }
  };
  detail.onchange = render;

  api<string>('/api/changelog').then(
    (md) => {
      releases = parseChangelog(md);
      render();
    },
    (e) => (list.textContent = `讀取失敗：${(e as Error).message}`),
  );
}

// ---------------------------------------------------------------- 說明

/** `data-help="<dialog id>"` 的按鈕開啟對應的說明視窗。 */
function setupHelp() {
  document.querySelectorAll<HTMLElement>('[data-help]').forEach((btn) => {
    const dlg = $<HTMLDialogElement>(btn.dataset.help!);
    btn.onclick = () => {
      dlg.showModal();
      dlg.scrollTop = 0;
    };
  });
  document.querySelectorAll<HTMLDialogElement>('dialog.help-dialog').forEach((dlg) => {
    dlg.querySelector<HTMLButtonElement>('[data-close]')!.onclick = () => dlg.close();
    // 點視窗外（背景）也關閉；padding 區域的點擊目標同樣是 dialog，所以要比座標
    dlg.onclick = (ev) => {
      const r = dlg.getBoundingClientRect();
      const inside = ev.clientX >= r.left && ev.clientX <= r.right && ev.clientY >= r.top && ev.clientY <= r.bottom;
      if (ev.target === dlg && !inside) dlg.close();
    };
  });
}

// ---------------------------------------------------------------- 啟動

setupHelp();
setupLogin();
setupUpdate();
setupChangelog();
void loadVersion();
void refreshHealth();
void refreshAuth().then(() => checkUpdate(false)); // 靜默檢查；有新版按鈕變綠
