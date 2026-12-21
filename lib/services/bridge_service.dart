/// JavaScript helpers injected into the notrack.ai chat page.
///
/// The selectors are heuristic because notrack.ai has no public API.
class BridgeConfig {
  static const String chatUrl = 'https://notrack.ai/chat';
}

class BridgeScripts {
  /// Installs helper functions into the page.
  ///
  /// In normal (visible) mode it also installs a MutationObserver that pushes
  /// updates through `window.Bridge.postMessage` (webview_flutter channel).
  ///
  /// In headless mode (native background WebView) no observer is installed;
  /// Dart polls [snapshot] instead, which works even while the UI is in the
  /// background.
  static String installObserver({bool headless = false}) {
    final headlessLiteral = headless ? 'true' : 'false';
    return r'''
(function() {
  if (window.__ntBridgeInstalled) return true;
  if (!document.documentElement) return false;
  window.__ntBridgeInstalled = true;
  window.__ntLastSent = window.__ntLastSent || '';
  var HEADLESS_MODE = __HEADLESS__;

  function post(payload) {
    try {
      if (!HEADLESS_MODE && window.Bridge && window.Bridge.postMessage) {
        window.Bridge.postMessage(JSON.stringify(payload));
      }
    } catch (e) {}
  }

  function visible(el) {
    if (!el) return false;
    if (HEADLESS_MODE) {
      try {
        const s = window.getComputedStyle(el);
        if (s && (s.display === 'none' || s.visibility === 'hidden')) return false;
      } catch (e) {}
      return true;
    }
    const r = el.getBoundingClientRect();
    const s = window.getComputedStyle(el);
    return r.width > 0 && r.height > 0 && s.visibility !== 'hidden' && s.display !== 'none';
  }

  function cleanText(el) {
    if (!el) return '';
    try {
      const clone = el.cloneNode(true);
      const junk = clone.querySelectorAll('details, .think, .err, .meta, .reasoning-meta, button, script, style, .copy-code, .typing, .stream-typing, .thinking-timer');
      for (const n of junk) n.remove();
      let t = (clone.textContent || '').replace(/\u200b/g, '').replace(/\u00a0/g, ' ');
      t = t.replace(/[ \t]+\n/g, '\n').replace(/\n{3,}/g, '\n\n').trim();
      return t;
    } catch (e) {
      return ((el.innerText || el.textContent || '') + '').trim();
    }
  }

  function findInput() {
    // notrack.ai chat input: <textarea id="field">. Prefer by id, then
    // non-readonly textareas that are not the instruction field.
    const byId = document.getElementById('field');
    if (byId && visible(byId)) return byId;
    const t = Array.from(document.querySelectorAll('textarea')).filter(visible);
    const candidates = t.filter(function(el) {
      if (el.hasAttribute('readonly')) return false;
      const ph = el.getAttribute('placeholder') || '';
      if (/example/i.test(ph)) return false;
      return true;
    });
    if (candidates.length) return candidates[candidates.length - 1];
    if (t.length) return t[t.length - 1];
    const ce = Array.from(document.querySelectorAll('[contenteditable="true"]')).filter(visible);
    if (ce.length) return ce[ce.length - 1];
    const inputs = Array.from(document.querySelectorAll('input[type="text"]')).filter(visible);
    if (inputs.length) return inputs[inputs.length - 1];
    return null;
  }

  function findSendButton() {
    // notrack.ai send button: <button id="goBtn" title="Send (Enter)" aria-label="Send">
    const byId = document.getElementById('goBtn') || document.getElementById('sendBtn');
    if (byId && visible(byId)) return byId;
    const selectors = [
      'button[aria-label*="send" i]',
      'button[title*="send" i]',
      'button[type="submit"]',
      'form button'
    ];
    for (const sel of selectors) {
      const els = Array.from(document.querySelectorAll(sel)).filter(visible);
      if (els.length) return els[els.length - 1];
    }
    // fallback: button near input containing arrow/send-like text
    const buttons = Array.from(document.querySelectorAll('button')).filter(visible);
    for (const b of buttons) {
      const t = (b.innerText || b.textContent || '').trim().toLowerCase();
      const label = ((b.getAttribute('aria-label') || '') + ' ' + (b.getAttribute('title') || '')).toLowerCase();
      if (t === '↑' || t === 'send' || label.includes('send')) return b;
    }
    return buttons.length ? buttons[buttons.length - 1] : null;
  }

  function isBusy() {
    try {
      const stop = document.getElementById('stopBtn');
      if (stop && !stop.hidden) return true;
      const go = document.getElementById('goBtn');
      if (go && go.hidden) return true;
    } catch (e) {}
    return false;
  }

  function siteLimit() {
    // notrack.ai silently ignores submits longer than its per-message limit
    // (4,000 chars on the free plan; 12,000 Plus / 20,000 Pro). The page
    // states the current limit in words ("Messages up to 4,000 characters").
    try {
      const t = (document.body && document.body.innerText) || '';
      const m = t.match(/Messages\s+up\s+to\s+([\d,]+)\s+characters/i);
      if (m) {
        const n = parseInt(m[1].replace(/,/g, ''), 10);
        if (n > 0) return n;
      }
    } catch (e) {}
    try {
      const el = document.getElementById('field');
      if (el && el.maxLength && el.maxLength > 0) return el.maxLength;
    } catch (e) {}
    return 4000;
  }

  function isLoggedIn() {
    // notrack.ai lets you chat without an account and its page always contains
    // a "Sign in" link, so the account state cannot be inferred from text.
    // A usable composer is what matters for the bridge.
    return !!findInput();
  }

  function messageRole(row) {
    const cls = (row.className || '').toString().toLowerCase();
    const tokens = cls.split(/\s+/);
    if (tokens.indexOf('usr') !== -1) return 'user';
    for (const t of tokens) {
      if (t === 'syn' || t.indexOf('ag-') === 0 || t === 'assistant' || t === 'bot') return 'assistant';
    }
    return 'unknown';
  }

  function collectMessages() {
    // notrack.ai renders chat messages as .row divs inside #flow; the class
    // contains 'usr' for the user, and 'ag-a'/'ag-b'/'ag-c'/'syn' for AI speakers.
    const scope = document.getElementById('flow');
    const rows = Array.from((scope || document).querySelectorAll('.row'));
    const items = [];
    for (const r of rows) {
      if (!visible(r)) continue;
      // Skip the transient "thinking..." placeholder bubble.
      if (r.dataset && r.dataset.thinking === '1') continue;
      const role = messageRole(r);
      const body = r.querySelector('.message-body');
      const txt = cleanText(body || r);
      if (!txt || txt.length < 1) continue;
      if (items.length && items[items.length - 1].text === txt) continue;
      items.push({ role: role, text: txt });
    }
    return items.slice(-60);
  }

  function collectErrors() {
    try {
      const scope = document.getElementById('flow') || document;
      const out = [];
      for (const e of Array.from(scope.querySelectorAll('.err'))) {
        const t = (e.innerText || e.textContent || '').replace(/\s+/g, ' ').trim();
        if (t) out.push(t);
      }
      return out.slice(-20);
    } catch (e) {
      return [];
    }
  }

  function flushPendingStream() {
    // Hidden WebViews throttle requestAnimationFrame, so streamed deltas can
    // sit unflushed in memory. Push them to the DOM before reading it.
    try {
      if (typeof flushStreamText === 'function' && typeof stream !== 'undefined' && stream && stream.dirty) {
        flushStreamText();
      }
    } catch (e) {}
  }

  function snapshotObject() {
    flushPendingStream();
    const errs = collectErrors();
    return {
      ok: true,
      loggedIn: isLoggedIn(),
      hasInput: !!findInput(),
      hasSend: !!findSendButton(),
      busy: isBusy(),
      url: location.href,
      title: document.title || '',
      messages: collectMessages(),
      errors: errs
    };
  }

  function emitState() {
    post({
      type: 'state',
      loggedIn: isLoggedIn(),
      url: location.href,
      title: document.title,
      hasInput: !!findInput(),
      hasSend: !!findSendButton(),
      busy: isBusy()
    });
  }

  function emitMessages() {
    post({ type: 'messages', messages: collectMessages() });
  }

  window.__ntBridgeSend = function(text) {
    try {
      window.__ntLastSent = text;
      const input = findInput();
      if (!input) return JSON.stringify({ ok: false, error: 'input_not_found' });

      // The site silently ignores submits over its character limit, so fit
      // the text within the limit before typing it into the field.
      const limit = siteLimit();
      let sentText = String(text == null ? '' : text);
      if (limit > 0 && sentText.length > limit) {
        const marker = '\n...[trimmed]...\n';
        const budget = limit - marker.length;
        const headLen = Math.floor(budget * 0.72);
        const tailLen = budget - headLen;
        sentText = sentText.slice(0, headLen) + marker + sentText.slice(sentText.length - tailLen);
      }

      function acceptedNow() {
        try {
          if (input.disabled) return true;
          if (input.value === '') return true;
        } catch (e) {}
        // Submit ignored (busy / upload in progress / over limit): the text is
        // still sitting in the input, so report that the send was not accepted.
        return false;
      }

      input.focus();
      if (input.tagName === 'TEXTAREA' || input.tagName === 'INPUT') {
        const proto = input.tagName === 'TEXTAREA'
          ? window.HTMLTextAreaElement.prototype
          : window.HTMLInputElement.prototype;
        const nativeSetter = Object.getOwnPropertyDescriptor(proto, 'value');
        if (nativeSetter && nativeSetter.set) {
          nativeSetter.set.call(input, sentText);
        } else {
          input.value = sentText;
        }
        input.dispatchEvent(new Event('input', { bubbles: true }));
        input.dispatchEvent(new Event('change', { bubbles: true }));
      } else {
        input.textContent = sentText;
        input.dispatchEvent(new InputEvent('input', { bubbles: true, data: sentText, inputType: 'insertText' }));
      }

      const send = findSendButton();
      if (send) send.click();
      if (!acceptedNow()) {
        const form = input.closest('form');
        if (form) {
          try {
            if (form.requestSubmit) form.requestSubmit();
            else form.dispatchEvent(new Event('submit', { bubbles: true, cancelable: true }));
          } catch (e) {}
        }
      }
      if (!acceptedNow()) {
        try {
          input.dispatchEvent(new KeyboardEvent('keydown', { key: 'Enter', code: 'Enter', keyCode: 13, which: 13, bubbles: true, cancelable: true }));
          input.dispatchEvent(new KeyboardEvent('keyup', { key: 'Enter', code: 'Enter', keyCode: 13, which: 13, bubbles: true, cancelable: true }));
        } catch (e) {}
      }
      if (!acceptedNow()) {
        return JSON.stringify({ ok: false, error: 'site_ignored_submit', busy: isBusy(), hasInput: !!findInput(), sentText: sentText });
      }
      return JSON.stringify({ ok: true, sentText: sentText });
    } catch (e) {
      return JSON.stringify({ ok: false, error: String(e) });
    }
  };

  window.__ntBridgeStop = function() {
    try {
      const stop = document.getElementById('stopBtn');
      if (stop && !stop.hidden) {
        stop.click();
        return true;
      }
    } catch (e) {}
    return false;
  };

  window.__ntBridgeGetState = function() {
    emitState();
    emitMessages();
    return true;
  };

  window.__ntBridgeSnapshot = function() {
    try {
      return JSON.stringify(snapshotObject());
    } catch (e) {
      return JSON.stringify({ ok: false, error: String(e) });
    }
  };

  window.__ntBridgeDebug = function() {
    try {
      const out = snapshotObject();
      out.readyState = document.readyState;
      out.visibility = document.visibilityState;
      out.userAgent = navigator.userAgent;
      out.installed = !!window.__ntBridgeInstalled;
      out.cookies = (function() {
        try {
          return document.cookie ? 'present:' + document.cookie.length : 'none';
        } catch (e) { return 'error:' + e; }
      })();
      out.localStorageKeys = (function() {
        try { return Object.keys(localStorage).slice(0, 40); } catch (e) { return ['error:' + e]; }
      })();
      out.bodyText = ((document.body && document.body.innerText) || '').slice(0, 5000);
      const flow = document.getElementById('flow');
      out.flowHtmlTail = flow && flow.innerHTML ? flow.innerHTML.slice(-4000) : '';
      out.htmlSnippet = document.documentElement ? document.documentElement.outerHTML.slice(0, 1500) : '';
      return JSON.stringify(out);
    } catch (e) {
      return JSON.stringify({ ok: false, error: String(e) });
    }
  };

  if (!HEADLESS_MODE) {
    const observer = new MutationObserver(function() {
      clearTimeout(window.__ntEmitTimer);
      window.__ntEmitTimer = setTimeout(function() {
        emitState();
        emitMessages();
      }, 300);
    });
    try {
      observer.observe(document.documentElement || document.body, {
        childList: true,
        subtree: true,
        characterData: true
      });
    } catch (e) {}
    setInterval(function() { emitState(); }, 2000);
    emitState();
    emitMessages();
    post({ type: 'ready' });
  }
  return true;
})();
'''.replaceAll('__HEADLESS__', headlessLiteral);
  }

  static String sendMessage(String text) {
    final escaped = _jsString(text);
    return "(function(){try{if(!window.__ntBridgeSend)return JSON.stringify({ok:false,error:'not_ready'});return window.__ntBridgeSend($escaped);}catch(e){return JSON.stringify({ok:false,error:String(e)});}})();";
  }

  /// Stops an in-progress generation on the page (clicks the stop button).
  static String stop() {
    return "(function(){try{return !!(window.__ntBridgeStop && window.__ntBridgeStop());}catch(e){return false;}})();";
  }

  static String requestState() {
    return "window.__ntBridgeGetState && window.__ntBridgeGetState();";
  }

  /// Pollable snapshot of the page state, returned as a JSON string.
  static String snapshot() {
    return "(function(){try{if(!window.__ntBridgeSnapshot)return JSON.stringify({ok:false,error:'not_ready'});return window.__ntBridgeSnapshot();}catch(e){return JSON.stringify({ok:false,error:String(e)});}})();";
  }

  /// Verbose page state used by the diagnostics endpoint.
  static String debug() {
    return "(function(){try{if(!window.__ntBridgeDebug)return JSON.stringify({ok:false,error:'not_ready'});return window.__ntBridgeDebug();}catch(e){return JSON.stringify({ok:false,error:String(e)});}})();";
  }

  static String _jsString(String value) {
    final escaped = value
        .replaceAll('\\', r'\\')
        .replaceAll("'", r"\'")
        .replaceAll('\n', r'\n')
        .replaceAll('\r', r'\r')
        .replaceAll('\t', r'\t')
        .replaceAll('\u2028', r'\u2028')
        .replaceAll('\u2029', r'\u2029');
    return "'$escaped'";
  }
}
