/// JavaScript helpers injected into the notrack.ai chat page.
///
/// The selectors are heuristic because notrack.ai has no public API.
class BridgeConfig {
  static const String chatUrl = 'https://notrack.ai/chat';

  /// CSS selectors tried in order to find the message input.
  static const List<String> inputSelectors = [
    'textarea',
    '[contenteditable="true"]',
    'input[type="text"]',
  ];

  /// CSS selectors tried in order to find the send button.
  static const List<String> sendSelectors = [
    'button[aria-label*="send" i]',
    'button[title*="send" i]',
    'button[type="submit"]',
    'form button',
    'button.send',
  ];

  /// Selectors that likely contain chat messages.
  static const List<String> messageContainerSelectors = [
    '[class*="message"]',
    '[class*="chat"]',
    'main',
    'body',
  ];
}

class BridgeScripts {
  /// Installs helper functions into the page.
  ///
  /// In normal (visible) mode it also installs a MutationObserver that pushes
  /// updates through `window.Bridge.postMessage` (webview_flutter channel).
  ///
  /// In headless mode (native background WebView) no observer is installed;
  /// Flutter polls [snapshot] instead, which works even while the UI is in
  /// the background.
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

  function isLoggedIn() {
    // Heuristic: presence of chat input usually means chat UI is usable.
    // Also look for common account indicators.
    const input = findInput();
    const bodyText = document.body ? (document.body.innerText || '') : '';
    const hasSignIn = /sign in free|sign in/i.test(bodyText);
    const hasAccountHints = /sign out|logout|log out|profile|settings/i.test(bodyText);
    return !!input && (!hasSignIn || hasAccountHints);
  }

  function collectMessages() {
    // notrack.ai renders chat messages as .row divs; the class contains
    // 'usr' for the user, and 'ag-a'/'ag-b'/'ag-c'/'syn' for AI speakers.
    const rows = Array.from(document.querySelectorAll('.row'));
    const items = [];
    for (const r of rows) {
      if (!visible(r)) continue;
      const cls = (r.className || '').toString().toLowerCase();
      let role = 'unknown';
      if (cls.includes('usr')) {
        role = 'user';
      } else if (cls.includes('ag-') || cls.includes('assistant') || cls.includes('ai') || cls.includes('bot') || cls.includes('syn')) {
        role = 'assistant';
      }
      // Prefer the .message-body child; fall back to the row's own text.
      const body = r.querySelector('.message-body');
      let txt = body ? (body.innerText || body.textContent || '').trim() : (r.innerText || '').trim();
      if (!txt || txt.length < 1) continue;
      if (items.length && items[items.length - 1].text === txt) continue;
      items.push({ role: role, text: txt });
    }
    return items.slice(-50);
  }

  function emitState() {
    post({
      type: 'state',
      loggedIn: isLoggedIn(),
      url: location.href,
      title: document.title,
      hasInput: !!findInput(),
      hasSend: !!findSendButton()
    });
  }

  function emitMessages() {
    const messages = collectMessages();
    post({ type: 'messages', messages: messages });
  }

  window.__ntBridgeSend = function(text) {
    try {
      window.__ntLastSent = text;
      const input = findInput();
      if (!input) return JSON.stringify({ ok: false, error: 'input_not_found' });

      input.focus();
      if (input.tagName === 'TEXTAREA' || input.tagName === 'INPUT') {
        const proto = input.tagName === 'TEXTAREA'
          ? window.HTMLTextAreaElement.prototype
          : window.HTMLInputElement.prototype;
        const nativeSetter = Object.getOwnPropertyDescriptor(proto, 'value');
        if (nativeSetter && nativeSetter.set) {
          nativeSetter.set.call(input, text);
        } else {
          input.value = text;
        }
        input.dispatchEvent(new Event('input', { bubbles: true }));
        input.dispatchEvent(new Event('change', { bubbles: true }));
      } else {
        // contenteditable
        input.textContent = text;
        input.dispatchEvent(new InputEvent('input', { bubbles: true, data: text, inputType: 'insertText' }));
      }

      const send = findSendButton();
      if (send) {
        send.click();
      } else {
        // fallback: submit form or press Enter
        const form = input.closest('form');
        if (form) {
          if (form.requestSubmit) form.requestSubmit(); else form.submit();
        } else {
          input.dispatchEvent(new KeyboardEvent('keydown', { key: 'Enter', code: 'Enter', bubbles: true }));
          input.dispatchEvent(new KeyboardEvent('keyup', { key: 'Enter', code: 'Enter', bubbles: true }));
        }
      }
      return JSON.stringify({ ok: true });
    } catch (e) {
      return JSON.stringify({ ok: false, error: String(e) });
    }
  };

  window.__ntBridgeGetState = function() {
    emitState();
    emitMessages();
    return true;
  };

  window.__ntBridgeSnapshot = function() {
    try {
      return JSON.stringify({
        ok: true,
        loggedIn: isLoggedIn(),
        hasInput: !!findInput(),
        hasSend: !!findSendButton(),
        url: location.href,
        title: document.title || '',
        messages: collectMessages()
      });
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

  static String requestState() {
    return "window.__ntBridgeGetState && window.__ntBridgeGetState();";
  }

  /// Pollable snapshot of the page state, returned as a JSON string.
  static String snapshot() {
    return "(function(){try{if(!window.__ntBridgeSnapshot)return JSON.stringify({ok:false,error:'not_ready'});return window.__ntBridgeSnapshot();}catch(e){return JSON.stringify({ok:false,error:String(e)});}})();";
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
